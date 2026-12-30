/*
 * engine.js — the school answer engine, JavaScript port.
 *
 * Port of engine/Answer-Query.ps1 and engine/Alerts.ps1. The PowerShell is the
 * oracle; tests/questions.jsonl and tests/alerts.jsonl are the contract, and
 * web/tests.html replays both files in the browser. Unlike the Swift port,
 * this one is verified in a real JS runtime before shipping.
 *
 * No framework, no build step, no dependencies.
 *
 * DATES: every date is an "anchor" — a Date pinned to 12:00 UTC on the day in
 * question. Arithmetic uses the UTC accessors, so adding a day is always a
 * day, regardless of the viewer's time zone or a DST boundary. The district's
 * own time zone is used only to decide which day "today" is.
 */

(function (global) {
  'use strict';

  // ---------------------------------------------------------------- dates

  function anchor(y, m, d) {           // m is 1-based
    return new Date(Date.UTC(y, m - 1, d, 12, 0, 0));
  }

  function isoOf(dt) {
    const y = dt.getUTCFullYear();
    const m = String(dt.getUTCMonth() + 1).padStart(2, '0');
    const d = String(dt.getUTCDate()).padStart(2, '0');
    return `${y}-${m}-${d}`;
  }

  function fromISO(s) {
    if (typeof s !== 'string') return null;
    const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(s.trim());
    if (!m) return null;
    return anchor(+m[1], +m[2], +m[3]);
  }

  function addDays(dt, n) {
    const out = new Date(dt.getTime());
    out.setUTCDate(out.getUTCDate() + n);
    return out;
  }

  function addMonths(dt, n) {
    const out = new Date(dt.getTime());
    out.setUTCMonth(out.getUTCMonth() + n);
    return out;
  }

  function dayDiff(a, b) {
    return Math.round((b.getTime() - a.getTime()) / 86400000);
  }

  function weekday(dt) { return dt.getUTCDay(); }   // 0 = Sunday

  /** Monday-based week start, matching the PowerShell oracle. */
  function weekStart(dt) {
    const dow = weekday(dt);
    return addDays(dt, -(dow === 0 ? 6 : dow - 1));
  }

  /**
   * The calendar day a moment falls on in the district's own time zone, as an
   * anchor. A phone set to another zone - a family travelling, a server on
   * UTC - must still read "posted at 7 PM on Monday" as Monday, or "closed
   * tomorrow" lands on the wrong day.
   */
  function dayIn(timeZone, moment) {
    try {
      const parts = new Intl.DateTimeFormat('en-CA', {
        timeZone: timeZone || 'America/New_York',
        year: 'numeric', month: '2-digit', day: '2-digit'
      }).formatToParts(moment);
      const get = (t) => +parts.find((p) => p.type === t).value;
      return anchor(get('year'), get('month'), get('day'));
    } catch (e) {
      return anchor(moment.getFullYear(), moment.getMonth() + 1, moment.getDate());
    }
  }

  /** Today in the district's own time zone, as an anchor. */
  function todayIn(timeZone) {
    return dayIn(timeZone, new Date());
  }

  const FMT_CACHE = {};
  function fmtDate(dt, opts) {
    const key = JSON.stringify(opts);
    if (!FMT_CACHE[key]) {
      FMT_CACHE[key] = new Intl.DateTimeFormat('en-US', Object.assign({ timeZone: 'UTC' }, opts));
    }
    return FMT_CACHE[key].format(dt);
  }

  const dateLong  = (d) => fmtDate(d, { weekday: 'long', month: 'long', day: 'numeric', year: 'numeric' });
  const dateShort = (d) => fmtDate(d, { weekday: 'short', month: 'short', day: 'numeric' });
  const weekdayName = (d) => fmtDate(d, { weekday: 'long' });

  function dateRange(s, e) {
    if (isoOf(s) === isoOf(e)) return dateLong(s);
    const sy = s.getUTCFullYear(), ey = e.getUTCFullYear();
    if (sy === ey && s.getUTCMonth() === e.getUTCMonth()) {
      return `${fmtDate(s, { month: 'long' })} ${s.getUTCDate()}-${e.getUTCDate()}, ${sy}`;
    }
    if (sy === ey) {
      return `${fmtDate(s, { month: 'long', day: 'numeric' })} - ${fmtDate(e, { month: 'long', day: 'numeric' })}, ${sy}`;
    }
    return `${fmtDate(s, { month: 'long', day: 'numeric', year: 'numeric' })} - ${fmtDate(e, { month: 'long', day: 'numeric', year: 'numeric' })}`;
  }

  function time12(hhmm) {
    const m = /^(\d{1,2}):(\d{2})$/.exec(hhmm || '');
    if (!m) return hhmm || '';
    let h = +m[1];
    const ap = h >= 12 ? 'PM' : 'AM';
    h = h % 12 || 12;
    return `${h}:${m[2]} ${ap}`;
  }

  // ---------------------------------------------------------------- text

  function normalize(q) {
    if (!q) return '';
    let s = String(q).toLowerCase();
    s = s.replace(/[‘’ʼ]/g, "'").replace(/[“”]/g, '"');
    s = s.replace(/&/g, ' and ');
    s = s.replace(/[^a-z0-9/:'\-. ]/g, ' ');
    // "2028-01-04" is one date with its year first. Left as it is, the end of
    // it reads as January 4 of no particular year.
    s = s.replace(/(^|[^0-9])(20\d{2})([-/.])(\d{1,2})\3(\d{1,2})(?![0-9])/g, '$1$4/$5/$2');
    // "jan 4 '28", "feb 15 28"
    s = s.replace(/(\d(?:st|nd|rd|th)?,?\s+)'(\d{2})(?![0-9])/g, '$120$2');
    s = s.replace(/((?:^|[^a-z])(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?\s+\d{1,2},?\s+)(2[7-9]|3\d)(?![0-9a-z:/-]|\s*(?:am|pm|min|hour|day|and|to|or)(?![a-z]))/g, '$120$2');
    // "What are todays hours", "thursdays dismissal time"
    s = s.replace(/(^|[^a-z])(today|tomorrow|tonight|yesterday)s(?![a-z])/g, "$1$2's")
      .replace(/(^|[^a-z])((?:mon|tues|wednes|thurs|fri)day)s(?= (?:school |early |half |single |delayed |late )*(?:dismissal|schedule|hours|times?|start|opening|session|bells?)(?![a-z]))/g, "$1$2's");
    s = s.replace(/\s+/g, ' ').trim();
    // "Closed for MLK" is about the holiday. "Is MLK closed" is about the
    // school.
    return s.replace(/(^|[^a-z])(for|on) (?:mlk|martin luther king)(?: jr)?(?: day)?(?! ?[a-z]*(?: ?(?:school|elementary)))(?![a-z])/g, '$1$2 mlk day');
  }

  /**
   * The year a question names on its own, or 0: "christmas 2028", "january 4
   * next year". Not the two halves of a school year, "2026-27". An answer
   * about another year than the one asked for is a wrong answer, however
   * right it is about its own.
   */
  function namedYear(norm, today) {
    const m = /(?:^|[^0-9])(?!20\d{2}\s*[-/]\s*(?:20)?\d{2}(?![0-9]))(20\d{2})(?![0-9])/.exec(norm);
    if (m && !/20\d{2}\s*[-/]\s*$/.test(norm.slice(0, m.index + 1))) return +m[1];
    if (/(?:^|[^a-z])next year(?![a-z])/.test(norm)) return today.getUTCFullYear() + 1;
    if (/(?:^|[^a-z])last year(?![a-z])/.test(norm)) return today.getUTCFullYear() - 1;
    return 0;
  }

  /**
   * The school year a question names, by the year it starts in, or 0:
   * "2027-2028", "2027-28", "next school year".
   */
  function namedSchoolYear(norm, today) {
    const m = /(?:^|[^0-9])20(\d{2})\s*[-/]\s*(?:20)?(\d{2})(?![0-9])/.exec(norm);
    if (m && +m[2] === (+m[1] + 1) % 100) return 2000 + +m[1];
    const now = today.getUTCFullYear() - (today.getUTCMonth() >= 6 ? 0 : 1);
    if (/(?:^|[^a-z])next school year(?![a-z])/.test(norm)) return now + 1;
    if (/(?:^|[^a-z])last school year(?![a-z])/.test(norm)) return now - 1;
    return 0;
  }

  function tokens(s) {
    return (s || '').split(/[^a-z0-9]+/i).filter(Boolean);
  }

  function escapeRe(s) {
    return String(s).replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  }

  /** Whole-word phrase containment, so "sun" does not match "sunday". */
  function containsPhrase(hay, needle) {
    if (!needle) return false;
    const pat = '(?:^|[^a-z0-9])' + escapeRe(needle).replace(/\\ /g, '\\s+') + '(?:[^a-z0-9]|$)';
    return new RegExp(pat).test(hay);
  }

  function matches(s, pattern) {
    try { return new RegExp(pattern).test(s); } catch (e) { return false; }
  }

  function capture(s, pattern) {
    try {
      const m = new RegExp(pattern).exec(s);
      return m || null;
    } catch (e) { return null; }
  }

  function terminated(s) {
    const t = String(s || '').trim();
    if (!t) return '';
    return /[.!?]$/.test(t) ? t : t + '.';
  }

  function htmlToText(html) {
    if (!html) return '';
    let t = String(html);
    t = t.replace(/<(script|style)\b[^>]*>[\s\S]*?<\/\1>/gi, ' ');
    t = t.replace(/<br\s*\/?>/gi, '\n');
    t = t.replace(/<\/(p|div|li|tr|h[1-6])>/gi, '\n');
    t = t.replace(/<[^>]+>/g, ' ');
    const ents = {
      '&amp;': '&', '&lt;': '<', '&gt;': '>', '&quot;': '"', '&#39;': "'",
      '&apos;': "'", '&nbsp;': ' ', '&rsquo;': '’', '&lsquo;': '‘',
      '&ldquo;': '“', '&rdquo;': '”', '&ndash;': '–',
      '&mdash;': '—', '&hellip;': '…'
    };
    t = t.replace(/&[a-z#0-9]+;/gi, (e) => (e in ents ? ents[e] : e));
    t = t.replace(/[ ​]/g, ' ');
    t = t.replace(/[ \t]+/g, ' ');
    t = t.replace(/^[ \t]+|[ \t]+$/gm, '');
    t = t.replace(/(\r?\n){2,}/g, '\n');
    return t.trim();
  }

  // ================================================================ engine

  /**
   * @param others  the other districts this app carries in full, so that a
   *                question naming one of their schools is answered from their
   *                calendar and never from this one. See `elsewhere`.
   * @param directory  every district the app can be pointed at, to know
   *                another town's name when it hears one. See `stranger`.
   */
  function AnswerEngine(pack, rules, others, directory) {
    this.pack = pack || {};
    this.rules = rules || {};
    this.directory = directory || [];
    this.others = (others || []).filter((p) => p && p !== pack &&
      ((p.district || {}).orgId || 0) !== ((this.pack.district || {}).orgId || 0));
    const d = this.pack.district || {};
    this.tz = d.timeZone || 'America/New_York';

    // Where an answer says it came from. These used to be four constants
    // pointing at Edison. They come from the information file now, so the
    // same engine answers for any district that runs the same website
    // software - which is several thousand of them.
    const site = String(d.url || '').replace(/\/+$/, '');
    const page = (p, fallback) => (d.pages && d.pages[p]) || (site ? site + fallback : '');
    this.urls = {
      site: site,
      calendar: page('calendar', '/page/district-yearly-calendar/'),
      events: page('events', '/events/'),
      hours: page('hours', '/page/school-hours/'),
      feed: page('feed', '/live-feed/')
    };
    // What to call the district when an answer names it.
    this.districtName = d.name || 'the district';
    this.districtShort = d.shortName || shortenDistrict(d.name) || 'the district';
    this.allSchoolsLabel = this.districtShort === 'the district'
      ? 'schools in the district'
      : this.districtShort + ' schools';

    // Names for the groupings a district uses beyond elementary/middle/high -
    // a preschool, an academy, a career centre. Its own, from its own file.
    this.levelLabels = d.levelLabels || {};

    // The district's own name is noise when searching its pages - every page
    // says it. Which words those are depends on the district, so the list is
    // built per district rather than written down.
    this.stop = new Set(STOP);
    for (const w of String(d.name || '').toLowerCase().split(/[^a-z0-9]+/)) {
      if (w.length > 2) this.stop.add(w);
    }

    // Whether this district publishes its school-day calendar at all.
    //
    // Plenty do not. They publish events - board meetings, job fairs,
    // graduations - and keep term dates in a PDF elsewhere. Conroe ISD is
    // one: 66 entries and not a closing or a break among them. A sample of twelve districts suggested about half are like this.
    //
    // It matters because without it every weekday looks like a normal school
    // day, and "is there school tomorrow" is answered "yes, open" purely
    // because the date is a Tuesday. That is a guess dressed as a fact, and
    // the day it is wrong is a holiday.
    //
    // Nor is it enough to list the first and last day, or the half days. Only
    // a calendar that lists days off has said anything about the rest.
    //
    // The same goes for one school. Where the days off are published school by
    // school, a school's calendar speaks for that school and for no other.
    this.schoolsWithSchedule = new Set();
    this.districtSchedule = false;
    for (const e of (this.pack.calendar || [])) {
      if (OFF_KINDS.indexOf(e.kind) < 0) continue;
      if (e.scope !== 'district') for (const id of (e.schoolIds || [])) this.schoolsWithSchedule.add(id);
      else if (!this.pack.perSchool) this.districtSchedule = true;
      else for (const s of (this.pack.schools || [])) this.schoolsWithSchedule.add(s.id);
    }
    // Whether each school keeps its own hours, rather than each level.
    this.schoolBells = (this.pack.bells || []).some((b) => b.schoolId);
    // Set when nobody can see this district's emergency closings from here.
    // The calendar still says which days are off, but "open" then only means
    // "planned to be open", and every such answer says so.
    const c = this.pack.closings;
    this.blind = c && c.seen === false ? c : null;
    this.openDay = this.rules.openDay ? new RegExp(this.rules.openDay, 'i') : null;
    this.publishesSchoolSchedule = this.districtSchedule || this.schoolsWithSchedule.size > 0;
  }

  /**
   * "Edison Township Public Schools" -> "Edison". "Conroe ISD" -> "Conroe".
   * Districts name themselves in half a dozen house styles; what a parent
   * calls theirs is almost always the first distinctive word or two.
   */
  function shortenDistrict(name) {
    if (!name) return '';
    let s = String(name)
      .replace(/\b(independent|unified|consolidated|community|county|township|city|area|regional|local|joint|union|central|public|charter)\b/gi, ' ')
      .replace(/\b(school district|schools district|school system|schools|school|district|isd|usd|cusd|cisd|sd|psd|cs|academy|academies|corporation|corp)\b/gi, ' ')
      .replace(/\s+/g, ' ')
      .trim();
    // Everything was a qualifier (e.g. "Central School District"): keep the
    // original rather than returning nothing.
    if (!s) s = String(name).replace(/\s+/g, ' ').trim();
    const words = s.split(' ').filter(Boolean);
    return words.slice(0, 2).join(' ');
  }

  AnswerEngine.prototype.today = function () { return todayIn(this.tz); };

  // ---------------------------------------------------------------- slots

  AnswerEngine.prototype.resolveMonthDay = function (month, day, year, today) {
    if (!(month >= 1 && month <= 12) || !(day >= 1 && day <= 31)) return null;
    if (year) {
      const d = anchor(year, month, day);
      if (d.getUTCMonth() + 1 !== month || d.getUTCDate() !== day) return null;
      return d;
    }
    // No year: future readings are cheap, past ones cost triple, so in
    // November "march 10" means next March.
    const base = today.getUTCFullYear();
    let best = null, bestScore = Infinity;
    [base - 1, base, base + 1].forEach((y) => {
      const cand = anchor(y, month, day);
      if (cand.getUTCMonth() + 1 !== month || cand.getUTCDate() !== day) return;
      const delta = dayDiff(today, cand);
      const score = delta >= -3 ? Math.abs(delta) : Math.abs(delta) * 3;
      if (score < bestScore) { bestScore = score; best = cand; }
    });
    return best;
  };

  /** "The 18th": the next one, or the next that is the weekday they said. */
  AnswerEngine.prototype.nextDayOfMonth = function (day, today, wd) {
    let first = null;
    for (let i = 0; i < 4; i++) {
      const s = addMonths(anchor(today.getUTCFullYear(), today.getUTCMonth() + 1, 1), i);
      const d = addDays(s, day - 1);
      if (day < 1 || d.getUTCMonth() !== s.getUTCMonth() || d < today) continue;
      if (wd === undefined || weekday(d) === wd) return d;
      first = first || d;
    }
    return first;
  };

  AnswerEngine.prototype.nextWeekday = function (from, target, strictlyAfter) {
    const start = strictlyAfter ? addDays(from, 1) : from;
    for (let i = 0; i < 8; i++) {
      const d = addDays(start, i);
      if (weekday(d) === target) return d;
    }
    return from;
  };

  // ---- days said in relation to another day

  const COUNT_WORDS = { a: 1, an: 1, one: 1, two: 2, three: 3, four: 4, five: 5, six: 6,
                        seven: 7, eight: 8, nine: 9, ten: 10, couple: 2 };
  const COUNT = '(?:a (?=couple))?(\\d{1,3}|' + Object.keys(COUNT_WORDS).join('|') + ')( of)?';
  const countOf = (w) => (w in COUNT_WORDS ? COUNT_WORDS[w] : +w);

  /** Easter Sunday, by the anonymous Gregorian method. */
  function easterOf(y) {
    const a = y % 19, b = Math.floor(y / 100), c = y % 100;
    const d = Math.floor(b / 4), e = b % 4, f = Math.floor((b + 8) / 25);
    const g = Math.floor((b - f + 1) / 3), h = (19 * a + b - d - g + 15) % 30;
    const i = Math.floor(c / 4), k = c % 4, l = (32 + 2 * e + 2 * i - h - k) % 7;
    const m = Math.floor((a + 11 * h + 22 * l) / 451), n = h + l - 7 * m + 114;
    return anchor(y, Math.floor(n / 31), (n % 31) + 1);
  }

  /** One year's date for a holiday that moves: see movingHolidays in the rules. */
  function movingHoliday(rule, y) {
    if (rule[0] === 'easter') return addDays(easterOf(y), rule[1]);
    const month = rule[0], wd = rule[1], nth = rule[2];
    let d;
    if (nth > 0) {
      const first = anchor(y, month, 1);
      d = addDays(first, (wd - weekday(first) + 7) % 7 + (nth - 1) * 7);
    } else {
      const last = addDays(addMonths(anchor(y, month, 1), 1), -1);
      d = addDays(last, -((weekday(last) - wd + 7) % 7));
    }
    return addDays(d, rule[3] || 0);
  }

  /** The likeliest of several dates: a past one costs three times as much. */
  function likeliest(dates, today) {
    let best = null, bestScore = Infinity;
    for (const c of dates) {
      const delta = dayDiff(today, c);
      const score = delta >= -3 ? Math.abs(delta) : Math.abs(delta) * 3;
      if (score < bestScore) { bestScore = score; best = c; }
    }
    return best;
  }

  /**
   * A day named inside a week or a month: "Friday of next week", "next week
   * Friday", "Thursday or Friday next week", "the first Friday of March".
   * The week was found and the day in it lost, so one day was answered with
   * five, or a month.
   */
  AnswerEngine.prototype.dayWithin = function (norm, today, school) {
    const wd = this.rules.weekdays || {}, edge = '(?:^|[^a-z0-9])';
    const names = Object.keys(wd).sort((a, b) => b.length - a.length).map(escapeRe).join('|');
    const months = Object.keys(this.rules.months || {}).sort((a, b) => b.length - a.length).map(escapeRe).join('|');
    if (!names || !months) return null;
    const at = (w) => (wd[w] + 6) % 7;                       // Monday is 0
    const week = (w) => addDays(weekStart(today), /after/.test(w) ? 14 : /^(?:last|past)/.test(w) ? -7
      : /^this/.test(w) ? (weekday(today) === 0 ? 7 : 0) : 7);
    const WEEK = `(week after next(?! (?:${names}|week|month|year|school|holiday|break|recess|vacation|day)(?![a-z]))|(?:next|this|last|past|coming|following) week)(?:'s)?`;
    const JOIN = '\\s*(-|to|through|thru|until|till|and|or|/)\\s*';
    const day = (d, g) => ({ start: d, end: d, isRange: false, phrase: g[0].trim() });
    const days = (s, a, join, b) => {
      let x = at(a), y = at(b);
      if (x > y && /^(?:and|or|\/)$/.test(join)) { const z = x; x = y; y = z; }
      const from = addDays(s, x), to = addDays(s, y);
      return x < y ? { start: from, end: to, isRange: true, phrase: `${dateShort(from)} to ${dateShort(to)}` } : null;
    };

    let g = capture(norm, `${edge}(${names})${JOIN}(${names}),? (?:(?:of|in|during|on) )?(?:the )?${WEEK}(?![a-z])`);
    if (g) return days(week(g[4]), g[1], g[2], g[3]);
    g = capture(norm, `${edge}(?:the )?${WEEK},? (?:on )?(${names})${JOIN}(${names})(?![a-z])`);
    if (g) return days(week(g[1]), g[2], g[3], g[4]);
    g = capture(norm, `${edge}(${names}),? (?:(?:of|in|during|on) )?(?:the )?${WEEK}(?![a-z])`);
    if (g) return day(addDays(week(g[2]), at(g[1])), g);
    g = capture(norm, `${edge}(?:the )?${WEEK},? (?:on )?(?:the )?(${names})(?![a-z])`);
    if (g) return day(addDays(week(g[1]), at(g[2])), g);
    g = capture(norm, `${edge}(${names}) in ${COUNT} weeks?(?![a-z])`);
    if (g) return day(addDays(weekStart(today), 7 * countOf(g[2]) + at(g[1])), g);

    // "Friday of the first week of March", "the Friday of the week of April 5"
    g = capture(norm, `${edge}(${names}) (?:of|in|during) (?:the )?((?:(?:first|second|third|last) )?week (?:of|in|before|after) .+)$`);
    if (g) {
      const r = this.resolveDate(g[2], today, school);
      if (r && r.isRange && dayDiff(r.start, r.end) === 6) return day(addDays(r.start, at(g[1])), g);
    }
    g = capture(norm, `${edge}(first|1st|second|2nd|third|3rd|fourth|4th|last) (${names}) (?:of|in) (?=(.+)$)(?:next month|this month|last month|${months})(?![a-z])`);
    if (g) {
      const r = this.resolveDate(g[3], today, school), nth = { '1st': 0, second: 1, '2nd': 1, third: 2, '3rd': 2, fourth: 3, '4th': 3 }[g[1]] || 0;
      if (r && r.isRange && r.start.getUTCDate() === 1 && dayDiff(r.start, r.end) >= 27) {
        if (g[1] === 'last') return day(addDays(r.end, -((weekday(r.end) - wd[g[2]] + 7) % 7)), g);
        return day(addDays(r.start, (wd[g[2]] - weekday(r.start) + 7) % 7 + 7 * nth), g);
      }
    }
    g = capture(norm, `${edge}(?:the )?week after next(?! (?:${names}|week|month|year|school|holiday|break|recess|vacation|day)(?![a-z]))(?![a-z])`);
    if (g) { const s = week('after'); return { start: s, end: addDays(s, 6), isRange: true, phrase: 'week after next' }; }
    return null;
  };

  /**
   * What to say about a date there is no such day as, or null: "February 30",
   * "2/30/2027". It was answered with the whole of February, or with today.
   */
  AnswerEngine.prototype.noSuchDate = function (norm, today) {
    const months = this.rules.months || {}, year = namedYear(norm, today), sy = year ? 0 : namedSchoolYear(norm, today);
    const alt = Object.keys(months).sort((a, b) => b.length - a.length).map(escapeRe).join('|');
    if (!alt) return null;
    const NOT = '(?![0-9/:]|\\s*(?:am|pm|a\\.m|p\\.m|minutes?|mins?|hours?|days?|weeks?|students?|kids?|percent)(?![a-z]))';
    const YEAR = '(?:\\s*,?\\s*(20\\d{2})(?!\\s*[-/]\\s*(?:20)?\\d{2}(?![0-9])))?';
    const name = (mo) => fmtDate(anchor(2026, mo, 1), { month: 'long' });
    const bad = (mo, d, y) => {
      y = y || year || (sy ? (mo >= 7 ? sy : sy + 1) : 0);
      if (d < 1 || (y ? d <= dayDiff(anchor(y, mo, 1), addMonths(anchor(y, mo, 1), 1)) : !!this.resolveMonthDay(mo, d, 0, today))) return '';
      const yr = y || today.getUTCFullYear() + (mo < today.getUTCMonth() + 1 - 6 ? 1 : 0);
      const has = dayDiff(anchor(yr, mo, 1), addMonths(anchor(yr, mo, 1), 1));
      return `There is no ${name(mo)} ${d}${y ? ', ' + y : ''}. ${name(mo)}${mo === 2 ? ' ' + yr : ''} has ${has} days. Which day did you mean?`;
    };
    // The end of "February 25 to 30" as well.
    let g = capture(norm, `(?:^|[^a-z])(${alt})\\.?\\s+(\\d{1,2})(?:st|nd|rd|th)?\\s*(?:-|to|through|thru|until|till|and|or)\\s*(?:(${alt})\\.?\\s+)?(\\d{1,2})(?:st|nd|rd|th)?${YEAR}${NOT}`);
    if (g) {
      const t = bad(months[g[1]], +g[2], +g[5] || 0) || (+g[4] <= 31 ? bad(months[g[3] || g[1]], +g[4], +g[5] || 0) : '');
      if (t) return t;
    }
    g = capture(norm, `(?:^|[^a-z])(${alt})\\.?\\s+(\\d{1,2})(?:st|nd|rd|th)?${YEAR}${NOT}`);
    if (g) {
      // "March 45" is a slip. "The May 90 day review" is not a date.
      return +g[2] <= 31 || g[3] || /\d$/.test(norm) ? bad(months[g[1]], +g[2], +g[3] || 0) || null : null;
    }
    g = capture(norm, `(?:^|[^0-9:./-])(\\d{1,2})(?:st|nd|rd|th)?\\s+(?:day\\s+)?(?:of\\s+)?(${alt})\\.?${YEAR}(?![0-9a-z])`);
    if (g) return (+g[1] <= 31 && bad(months[g[2]], +g[1], +g[3] || 0)) || null;

    g = capture(norm, '(?:^|[^0-9/.:-])(\\d{1,2})([/-])(\\d{1,2})(?:\\2(\\d{4}|\\d{2}))?(?![0-9/-])');
    if (!g) return null;
    const mo = +g[1], d = +g[3], y = g[4] ? +g[4] + (+g[4] < 100 ? 2000 : 0) : 0;
    if (mo >= 1 && mo <= 12 && d >= 1 && d <= 31) return (g[4] || g[2] === '/') && bad(mo, d, y) || null;
    if (!g[4]) return null;                                  // "24/7", "50/50"
    const turned = d >= 1 && d <= 12 && mo >= 1 && this.resolveMonthDay(d, mo, y, today);
    const like = turned ? `${d}/${mo}/${g[4]}` : `1/15/${g[4]}`;
    return `I can't read ${mo}/${d}/${g[4]} as a date. ${turned ? `If you mean ${dateLong(turned)}, ask with the month first: ${like}.` : `Put the month first, like ${like}.`}`;
  };

  /**
   * "in 3 days", "a week from Monday", "two weeks ago", "the day after
   * Christmas", "the Friday after Thanksgiving", "the week of April 5". These
   * used to be read as today, because the words around the day were not
   * understood and the day itself was never found.
   */
  AnswerEngine.prototype.relativeDate = function (norm, today, school) {
    const one = (d, m, holiday) => ({ start: d, end: d, isRange: false, phrase: m[0].trim(), holiday: !!holiday });
    const edge = '(?:^|[^a-z0-9])';
    let g = capture(norm, edge + 'in ' + COUNT + ' (day|week)s?(?![a-z0-9])');
    // "Friday in two weeks" is a Friday.
    if (g && g[3] === 'week') { const r = this.dayWithin(norm, today, school); if (r) return r; }
    if (g) return one(addDays(today, countOf(g[1]) * (g[3] === 'week' ? 7 : 1)), g);
    g = capture(norm, edge + COUNT + ' (day|week)s? ago(?![a-z0-9])');
    if (g) return one(addDays(today, -countOf(g[1]) * (g[3] === 'week' ? 7 : 1)), g);

    // Something counted from another day, which is worked out on its own.
    const from = (rest) => {
      if (/^now(?![a-z0-9])/.test(rest)) return { start: today, end: today, isRange: false, phrase: 'now' };
      const r = this.resolveDate(rest, today, school);
      return r && !r.isRange ? r : null;
    };
    g = capture(norm, edge + COUNT + ' (day|week)s? (before|after|from) (.+)$');
    if (g) {
      const r = from(g[5]);
      const n = countOf(g[1]) * (g[3] === 'week' ? 7 : 1);
      if (r) return one(addDays(r.start, g[4] === 'before' ? -n : n), g, r.holiday);
    }
    g = capture(norm, edge + 'day (before|after) (.+)$');
    if (g && !/(?:^|[^a-z])last (?:\w+ )?day before(?![a-z])/.test(norm)) {
      // "Christmas break" is not Christmas.
      const named = /(?:^|[^a-z])(?:break|recess|vacation)(?![a-z])/.test(g[2]) ? null : from(g[2]);
      const edge = named ? null : this.breakEdge(g[2], g[1], today, school), r = named || edge || from(g[2]);
      // The day before spring break is the Friday, though it starts on Monday.
      if (edge) while (weekday(addDays(edge.start, g[1] === 'before' ? -1 : 1)) % 6 === 0) edge.start = addDays(edge.start, g[1] === 'before' ? -1 : 1);
      if (r) return one(addDays(r.start, g[1] === 'before' ? -1 : 1), g, r.holiday);
    }
    const inWeek = this.dayWithin(norm, today, school);
    if (inWeek) return inWeek;
    g = capture(norm, edge + 'week (of|before|after) (.+)$');
    if (g) {
      const r = from(g[2]);
      if (r) {
        const s = addDays(weekStart(r.start), g[1] === 'of' ? 0 : g[1] === 'before' ? -7 : 7);
        return { start: s, end: addDays(s, 6), isRange: true, phrase: 'the week of ' + dateShort(s) };
      }
    }
    const wd = this.rules.weekdays || {};
    const names = Object.keys(wd).sort((a, b) => b.length - a.length).map(escapeRe).join('|');
    g = names && capture(norm, edge + '(' + names + ') (before|after) (.+)$');
    if (g) {
      const r = from(g[3]);
      if (r) {
        const back = (weekday(r.start) - wd[g[1]] + 7) % 7 || 7;
        return one(addDays(r.start, g[2] === 'before' ? -back : 7 - back % 7), g, r.holiday);
      }
    }
    return null;
  };

  /** The first or the last day of the break a question names, or of Thanksgiving. */
  AnswerEngine.prototype.breakEdge = function (rest, side, today, school) {
    if (/^(?:the )?thanksgiving(?! (?:break|recess|vacation|holiday))/.test(rest)) return this.holidayDate('thanksgiving day', today, school);
    // "The break": the next one.
    const next = /^(?:the |our )?(?:break|recess|vacation)(?![a-z])/.test(rest);
    const syn = next ? ['break', 'recess', 'vacation'] : (this.rules.breaks || {})[this.resolveBreak(rest)];
    if (!syn) return null;
    const own = (this.pack.calendar || []).filter((e) => OFF_KINDS.indexOf(e.kind) >= 0 && (!next || (e.kind === 'break' && (side === 'before' ? e.date : e.endDate || e.date) >= isoOf(today))) && (e.scope === 'district' || (school && (e.schoolIds || []).indexOf(school.id) >= 0)) &&
      syn.some((w) => String(e.title || '').toLowerCase().indexOf(w) >= 0));
    const days = own.map((e) => fromISO(side === 'before' ? e.date : e.endDate || e.date));
    const d = next ? days.sort((a, b) => a - b)[0] : likeliest(days, today);
    return d ? { start: d, end: d, isRange: false, holiday: true } : null;
  };

  /**
   * A holiday whose date changes every year. Some follow a rule ("the third
   * Monday in January"). The rest follow another calendar, and are looked for
   * on the school's own rather than worked out.
   */
  AnswerEngine.prototype.holidayDate = function (norm, today, school) {
    const q = norm.replace(/'/g, ''), sy = namedSchoolYear(norm, today);
    let year = namedYear(norm, today);
    const moving = this.rules.movingHolidays || {}, listed = this.rules.calendarHolidays || {};
    const names = Object.keys(moving).concat(Object.keys(listed)).sort((a, b) => b.length - a.length);
    for (const n of names) {
      if (!containsPhrase(q, n)) continue;
      let dates;
      if (moving[n]) {
        const y = today.getUTCFullYear();
        // Easter and the rest fall in the same half of the year whatever the year.
        if (!year && sy) year = sy + (movingHoliday(moving[n], y).getUTCMonth() >= 6 ? 0 : 1);
        dates = (year ? [year] : [y - 1, y, y + 1]).map((yr) => movingHoliday(moving[n], yr));
      } else {
        dates = (this.pack.calendar || []).filter((e) =>
          (SCHEDULE_KINDS.indexOf(e.kind) >= 0 || e.kind === 'check') &&
          (e.scope === 'district' || (school && (e.schoolIds || []).indexOf(school.id) >= 0)) &&
          listed[n].some((w) => String(e.title || '').toLowerCase().indexOf(w) >= 0))
          .map((e) => fromISO(e.date)).filter((d) => d && (!year || d.getUTCFullYear() === year) && (!sy || (isoOf(d) >= `${sy}-07-01` && isoOf(d) < `${sy + 1}-07-01`)));
      }
      const d = likeliest(dates, today);
      return d ? { start: d, end: d, isRange: false, phrase: n, holiday: true } : null;
    }
    return null;
  };

  /** "The next one": not "next week", and not "the next day off after Christmas". */
  function wantsNext(norm) {
    const t = norm.replace(/(^|[^a-z])next (school )?(year|month|week|(?:mon|tues?|wed(?:nes)?|thu(?:rs?)?|fri|satur|sun)(?:day)?)(?![a-z])/g, '$1');
    return /\b(next|upcoming|coming)\b/.test(t) && !/\b(?:next|upcoming|coming)\b.*\b(after|before|until|since)\b/.test(t);
  }
  const LOOKS_BACK = /\b(was|were|did|had|previous|ago|last(?! (?:full |school )*day))\b/;

  /**
   * The day a question names. "When is the next Veterans Day", on December
   * 30, was answered with the one in November.
   */
  AnswerEngine.prototype.resolveDate = function (norm, today, school) {
    const r = this.resolveDay(norm, today, school);
    if (!this.gone(r, norm, today)) return r;
    for (const y of [r.start.getUTCFullYear(), r.start.getUTCFullYear() + 1, r.start.getUTCFullYear() + 2]) {
      const n = this.resolveDay(`${norm} ${y}`, today, school);
      if (n && n.end >= today) return Object.assign(n, { phrase: r.phrase });
    }
    return null;
  };

  /** Whether that day has been, for a question about the next one. */
  AnswerEngine.prototype.gone = function (r, norm, today) {
    return !!r && r.end < today && !namedYear(norm, today) && !namedSchoolYear(norm, today) && !LOOKS_BACK.test(norm) &&
      (wantsNext(norm) || (!!r.holiday && !/^day (?:before|after) /.test(r.phrase || '') && /^(?:(?:so|and|hi|hey) )*when(?:'s|s)?\b(?!.*\b(?:out|dismiss\w*|close|start|open)\b)/.test(norm)));
  };

  AnswerEngine.prototype.resolveDay = function (norm, today, school) {
    const R = this.rules, year = namedYear(norm, today), sy = year ? 0 : namedSchoolYear(norm, today);
    // The year a month falls in, when the question names one.
    const yearOf = (mo) => year || (sy ? (mo >= 7 ? sy : sy + 1) : 0);

    // "How many days off in three weeks" counts; it does not name a day.
    if (!COUNTING_RE.test(norm)) {
      const rel = this.relativeDate(norm, today, school);
      if (rel) return rel;
    }

    // "The last week of March" is not last week.
    const wk = capture(norm, `(?:^|[^a-z])(first|second|third|last) week (?:of|in) (${Object.keys(R.months || {}).sort((a, b) => b.length - a.length).map(escapeRe).join('|')})(?![a-z])`);
    if (wk) {
      const mo = R.months[wk[2]], y = yearOf(mo) || today.getUTCFullYear() + (mo < today.getUTCMonth() + 1 - 6 ? 1 : 0), s = anchor(y, mo, 1);
      const start = wk[1] === 'last' ? weekStart(addDays(addMonths(s, 1), -1)) : addDays(weekStart(addDays(s, weekday(s) === 6 ? 2 : weekday(s) === 0 ? 1 : 0)), { first: 0, second: 7, third: 14 }[wk[1]]);
      return { start: start, end: addDays(start, 6), isRange: true, phrase: `the ${wk[1]} week of ${wk[2]}` };
    }

    // 1. week / month ranges
    if (containsPhrase(norm, 'last week')) {
      const s = addDays(weekStart(today), -7);
      return { start: s, end: addDays(s, 6), isRange: true, phrase: 'last week' };
    }
    if (containsPhrase(norm, 'last month')) {
      const s = addMonths(anchor(today.getUTCFullYear(), today.getUTCMonth() + 1, 1), -1);
      return { start: s, end: addDays(addMonths(s, 1), -1), isRange: true, phrase: 'last month' };
    }
    if (containsPhrase(norm, 'next week')) {
      const s = addDays(weekStart(today), 7);
      return { start: s, end: addDays(s, 6), isRange: true, phrase: 'next week' };
    }
    if (containsPhrase(norm, 'this week')) {
      // Asked on a Sunday, it is the week that starts tomorrow.
      const s = addDays(weekStart(today), weekday(today) === 0 ? 7 : 0);
      return { start: s, end: addDays(s, 6), isRange: true, phrase: 'this week' };
    }
    if (containsPhrase(norm, 'next month')) {
      const s = addMonths(anchor(today.getUTCFullYear(), today.getUTCMonth() + 1, 1), 1);
      return { start: s, end: addDays(addMonths(s, 1), -1), isRange: true, phrase: 'next month' };
    }
    if (containsPhrase(norm, 'this month')) {
      const s = anchor(today.getUTCFullYear(), today.getUTCMonth() + 1, 1);
      return { start: s, end: addDays(addMonths(s, 1), -1), isRange: true, phrase: 'this month' };
    }

    // "Tomorrow and Friday": all of it. A time of day is asked of one day.
    const names = Object.keys(R.weekdays || {}).sort((a, b) => b.length - a.length).map(escapeRe).join('|');
    const two = names && !/\btime\b|^when\b/.test(norm) && capture(norm, `(?:^|[^a-z])(today|tomorrow)\\s*(?:and|or|through|thru|to|until)\\s*(tomorrow|${names})(?![a-z])`);
    if (two && two[1] !== two[2]) {
      const a = addDays(today, two[1] === 'tomorrow' ? 1 : 0), z = two[2] === 'tomorrow' ? addDays(today, 1) : this.nextWeekday(a, R.weekdays[two[2]], true);
      return { start: a, end: z, isRange: true, phrase: `${dateShort(a)} to ${dateShort(z)}` };
    }

    // 2. relative day words, longest first so "day after tomorrow" wins
    const dw = R.dateWords || {};
    const dwKeys = Object.keys(dw).sort((a, b) => b.length - a.length);
    for (const k of dwKeys) {
      if (containsPhrase(norm, k)) {
        const d = addDays(today, dw[k].offsetDays | 0);
        return { start: d, end: d, isRange: false, phrase: k };
      }
    }

    // 3. month + day, either order
    const months = R.months || {};
    const monthNames = Object.keys(months).sort((a, b) => b.length - a.length);
    const alt = monthNames.map(escapeRe).join('|');

    // "Jan 15-18", "January 15 to January 19", "march 22 and 26": all of it.
    let g = capture(norm, `(?:^|[^a-z])(${alt})\\.?\\s+(\\d{1,2})(?:st|nd|rd|th)?\\s*(?:-|to|through|thru|until|till|and|or)\\s*(?:(${alt})\\.?\\s+)?(\\d{1,2})(?:st|nd|rd|th)?(?:\\s*,?\\s*(\\d{4}))?(?![0-9/:]|\\s*(?:am|pm|hours?|minutes?|days?|weeks?)(?![a-z]))`);
    if (g) {
      const m1 = months[g[1]], m2 = g[3] ? months[g[3]] : m1, y1 = g[5] ? +g[5] - (m2 < m1 ? 1 : 0) : yearOf(m1);
      const a = this.resolveMonthDay(m1, +g[2], y1, today);
      const z = a && this.resolveMonthDay(m2, +g[4], a.getUTCFullYear() + (m2 < m1 ? 1 : 0), today);
      if (z && z > a && dayDiff(a, z) <= 45) {
        return { start: a, end: z, isRange: true, phrase: `${dateShort(a)} to ${dateShort(z)}` };
      }
    }
    g = capture(norm, `(?:^|[^a-z])(${alt})\\.?\\s+(\\d{1,2})(?:st|nd|rd|th)?(?:\\s*,?\\s*(\\d{4})(?!\\s*[-/]\\s*(?:20)?\\d{2}(?![0-9])))?(?![0-9])`);
    if (g) {
      const d = this.resolveMonthDay(months[g[1]], +g[2], g[3] ? +g[3] : yearOf(months[g[1]]), today);
      if (d) return { start: d, end: d, isRange: false, phrase: `${g[1]} ${g[2]}` };
    }
    g = capture(norm, `(?:^|[^0-9])(\\d{1,2})(?:st|nd|rd|th)?\\s+(?:of\\s+)?(${alt})\\.?(?:\\s*,?\\s*(\\d{4})(?!\\s*[-/]\\s*(?:20)?\\d{2}(?![0-9])))?(?![0-9])`);
    if (g) {
      const d = this.resolveMonthDay(months[g[2]], +g[1], g[3] ? +g[3] : yearOf(months[g[2]]), today);
      if (d) return { start: d, end: d, isRange: false, phrase: `${g[1]} ${g[2]}` };
    }

    // 4. bare month name = that whole month. Before the numeric form, matching
    //    the order in Answer-Query.ps1.
    for (const n of monthNames) {
      if (!containsPhrase(norm, n)) continue;
      const mo = months[n];
      let yr = today.getUTCFullYear();
      if (yearOf(mo)) yr = yearOf(mo);
      else if (mo < today.getUTCMonth() + 1 - 6) yr++;
      const s = anchor(yr, mo, 1);
      return { start: s, end: addDays(addMonths(s, 1), -1), isRange: true, phrase: yearOf(mo) ? `${n} ${yr}` : n };
    }

    // 5. numeric M/D, M/D/YY
    g = capture(norm, '(?:^|[^0-9])(\\d{1,2})[/\\-](\\d{1,2})(?:[/\\-](\\d{2,4}))?(?![0-9])');
    if (g) {
      let yr = yearOf(+g[1]);
      if (g[3]) { yr = +g[3]; if (yr < 100) yr += 2000; }
      const d = this.resolveMonthDay(+g[1], +g[2], yr, today);
      if (d) return { start: d, end: d, isRange: false, phrase: `${g[1]}/${g[2]}` };
    }

    // 5b. named holidays. The calendar wins where it names the day itself, so
    //     "thanksgiving" lands on Thanksgiving Recess, not a bare date.
    const hol = R.holidays || {};
    for (const n of Object.keys(hol).sort((a, b) => b.length - a.length)) {
      if (!containsPhrase(norm, n)) continue;
      const md = hol[n];
      if (!md || md.length < 2) continue;
      const d = this.resolveMonthDay(+md[0], +md[1], yearOf(+md[0]), today);
      if (d) return { start: d, end: d, isRange: false, phrase: n, holiday: true };
    }
    const moved = this.holidayDate(norm, today, school);
    if (moved) return moved;

    // 6. weekday names
    const wd = R.weekdays || {};
    const wdKeys = Object.keys(wd).sort((a, b) => b.length - a.length);
    const anyDay = wdKeys.map(escapeRe).join('|');
    // "Monday the 18th" is the 18th. The Monday that is nearest may not be.
    g = anyDay && capture(norm, `(?:^|[^a-z])(${anyDay})\\s*,?\\s+(?:the\\s+)?(\\d{1,2})(?:st|nd|rd|th)(?![a-z0-9])`);
    if (g) {
      const d = this.nextDayOfMonth(+g[2], today, wd[g[1]]);
      if (d) return { start: d, end: d, isRange: false, phrase: `${g[1]} the ${g[2]}` };
    }
    // "Friday and Monday", "Monday through Thursday": all of it.
    g = anyDay && capture(norm, `(?:^|[^a-z])(?:(next|last|past)\\s+)?(${anyDay})\\s*(?:-|to|through|thru|until|till|and|or|/)\\s*(${anyDay})(?![a-z])`);
    if (g && g[1] !== 'last' && g[1] !== 'past' && wd[g[2]] !== wd[g[3]]) {
      const a = this.nextWeekday(today, wd[g[2]], g[1] === 'next'), z = this.nextWeekday(a, wd[g[3]], true);
      return { start: a, end: z, isRange: true, phrase: `${dateShort(a)} to ${dateShort(z)}` };
    }
    for (const n of wdKeys) {
      if (!containsPhrase(norm, n)) continue;
      const isNext = matches(norm, `(?:^|[^a-z])(?:next|coming)\\s+${escapeRe(n)}`);
      if (matches(norm, `(?:^|[^a-z])(last|past)\\s+${escapeRe(n)}`)) {
        const p = addDays(today, -((weekday(today) - wd[n] + 7) % 7 || 7));
        return { start: p, end: p, isRange: false, phrase: `last ${n}` };
      }
      // "Was school closed on Monday" is about the one that has been.
      if (!isNext && /^(?:(?:so|and|but|why|how come)\s+)*(?:was|were|did|had)(?:n't)?\b/.test(norm)) {
        const p = addDays(today, -((weekday(today) - wd[n] + 7) % 7));
        return { start: p, end: p, isRange: false, phrase: n };
      }
      const d = this.nextWeekday(today, wd[n], isNext);
      return { start: d, end: d, isRange: false, phrase: isNext ? `next ${n}` : n };
    }

    // 7. the weekend: this one, unless they said next
    if (containsPhrase(norm, 'weekend')) {
      const next = containsPhrase(norm, 'next weekend');
      const s = weekday(today) === 0 && !next ? today
        : addDays(this.nextWeekday(today, 6), next ? 7 : 0);
      const e = weekday(s) === 0 ? s : addDays(s, 1);
      return { start: s, end: e, isRange: true, phrase: next ? 'next weekend' : 'this weekend' };
    }

    return null;
  };

  AnswerEngine.prototype.resolveSchool = function (norm) {
    return this.matchSchool(norm).school;
  };

  /** The school a question names, and the words that named it. */
  AnswerEngine.prototype.matchSchool = function (norm) {
    // "Is school closed for MLK" is about the holiday, and "is MLK closed"
    // about the school.
    norm = norm.replace(/(^|[^a-z])(for|on) mlk day(?![a-z])/g, '$1$2 the holiday');
    let best = null, bestLen = 0, by = '';
    for (const s of (this.pack.schools || [])) {
      const terms = [s.name, s.shortName].concat(s.aliases || []);
      for (let t of terms) {
        t = String(t || '').toLowerCase().trim();
        if (t.length < 2 || t.length <= bestLen) continue;
        if (containsPhrase(norm, t)) { best = s; bestLen = t.length; by = t; }
      }
    }
    return { school: best, by: by };
  };

  // ------------------------------------------------- a school somewhere else

  /** What a question has to say to be about `p`, a district other than this one. */
  AnswerEngine.prototype.namesOf = function (p) {
    const here = (this.pack.district || {}).orgId || 0, there = (p.district || {}).orgId || 0;
    let say = p.names || [];
    if ((p.near || []).indexOf(here) >= 0) say = say.concat(p.nearNames || []);
    const next = (this.pack.neighbours || []).find((n) => n.orgId === there);
    if (next) {
      say = say.concat(next.say || []);
      // Their schools' names in full. A short one on its own - "Lincoln",
      // "Washington" - may be a birthday, or somebody's name.
      for (const s of (p.schools || [])) say = say.concat([s.name, s.shortName].filter((n) => / /.test(String(n || '').trim())));
    }
    return say;
  };

  const JOIN = '(?:,|&|/|and|or|nor|plus|vs|versus)', LEAD = '(?:(?:at|in|for|to|the|is|are|does|do|about|both|either)\\s+)*';
  /** The question without these names, and without the "and" that held them. */
  function cutNames(norm, names) {
    let t = norm;
    for (const n of names.filter(Boolean).slice().sort((a, b) => b.length - a.length)) {
      t = t.replace(new RegExp('(^|[^a-z0-9])' + escapeRe(n).replace(/\\?\s+/g, '\\s+') + "(?:'s|s')?(?=[^a-z0-9]|$)", 'g'), '$1\u0001');
    }
    return t.replace(new RegExp('\\u0001(?:\\s*\\u0001)+', 'g'), '\u0001')
      .replace(new RegExp('\\u0001\\s*' + JOIN + '(?![a-z])\\s*' + LEAD, 'g'), ' ')
      .replace(new RegExp('\\s*(?:,|&|/|\\s(?:and|or|nor|plus|vs|versus))\\s*' + LEAD + '\\u0001', 'g'), ' ')
      .replace(/\u0001/g, ' ').replace(/\s+/g, ' ').trim();
  }

  /** The names one school goes by, as they would be typed. */
  const schoolTerms = (s) => [s.name, s.shortName].concat(s.aliases || []).map((t) => String(t || '').toLowerCase().trim()).filter((t) => t.length > 1);

  /** Every school of this district that a question names, in the order named. */
  AnswerEngine.prototype.schoolsNamed = function (norm) {
    const found = [];
    // "Closed for Lincoln's birthday", "for MLK day": the day, not the school.
    let t = norm.replace(/(^|[^a-z])(for|on) mlk day(?![a-z])/g, '$1$2 the holiday')
      .replace(/\b(washington|lincoln|franklin|jefferson|martin luther king(?: jr)?|mlk)(?:'?s)? (?:day|birthday|holiday)\b/g, 'the holiday');
    for (let i = 0; i < 12; i++) {
      const m = this.matchSchool(t);
      if (!m.school) break;
      const re = new RegExp('(^|[^a-z0-9])' + escapeRe(m.by).replace(/\\?\s+/g, '\\s+') + '(?=[^a-z0-9]|$)');
      const at = t.search(re);
      if (at < 0) break;
      t = t.replace(re, (x, a) => a + '#'.repeat(x.length - a.length));
      if (!found.some((f) => f.school.id === m.school.id)) found.push({ school: m.school, by: m.by, at: at });
    }
    return found.sort((a, b) => a.at - b.at);
  };

  /** The names of this district itself that a question has in it. */
  AnswerEngine.prototype.namesHere = function (norm) {
    const d = this.pack.district || {}, id = d.orgId || 0, town = shortenDistrict(d.name || '').replace(/ (township|twp|boro|borough)$/i, '');
    let say = [d.name, d.shortName, town, 'our district', 'my district', 'our schools'].concat(this.pack.names || [], this.pack.nearNames || []);
    if (/\btownship\b/i.test(d.name || '')) say = say.concat(['the township', 'township schools', `${town} township`]);
    for (const o of this.others) for (const n of (o.neighbours || [])) if (n.orgId === id) say = say.concat(n.say || []);
    return say.map((n) => normalize(n)).filter((n, i, l) => n && l.indexOf(n) === i && containsPhrase(norm, n)).filter((n) => {
      // "Edison Academy in Edison" is an address.
      const at = new RegExp('(^|[^a-z0-9])' + escapeRe(n) + '(?![a-z0-9]|,?\\s+n\\.?j\\b)').exec(norm);
      return !!at && (/ /.test(n) || !/\b(?:in|near|of)$/.test(norm.slice(0, at.index + at[1].length).trim()));
    });
  };

  // "What time?", "what about Friday", "and the 27th": half a question, about
  // whatever the last one was about.
  const CARRIES_ON = /^(?:(?:what|how) about|what if|and|but|ok|okay|so|then|also|what time|when|why|how (?:long|late|early)|until when|which|who)\b/;

  /**
   * The other district this question is about, or null.
   *
   * "When is spring break at Edison Academy", from a family whose district is
   * Edison Township, was answered with the township's spring break. The
   * academy is in the same town and belongs to somebody else, with another
   * calendar, and a parent has no reason to know that the app does not.
   *
   * `both` when the question is about this district too. `here` and `there`
   * are then the question as each of the two is to be asked it.
   */
  AnswerEngine.prototype.elsewhere = function (norm, previous) {
    const own = this.matchSchool(norm);
    for (const p of this.others) {
      const names = this.namesOf(p).map((n) => normalize(n)).filter((n) => n && containsPhrase(norm, n))
        .sort((a, b) => b.length - a.length);
      const by = names[0];
      if (!by) continue;
      if (own.school && own.by.indexOf(by) >= 0) continue;      // this district has one of that name too
      const here = cutNames(norm, names.concat((p.schools || []).map((s) => String(s.name || '').toLowerCase()))), mine = this.schoolsNamed(here), town = this.namesHere(here);
      if (!mine.length && !town.length) return { pack: p, by: by, both: false, there: norm };
      const there = cutNames(norm, mine.map((m) => m.by).concat(town.filter((n) => !names.some((x) => containsPhrase(x, n)))));
      return { pack: p, by: by, both: true, here: here, there: there };
    }
    // "What time?", straight after a question about a school over there. Not
    // a question that names somebody here, and not a whole one: "is there
    // school on March 31" is about the district they chose.
    if (previous && previous.elsewhere && !own.school && !this.namesHere(norm).length && isFollowUpQuery(norm) && !/\b(us|we|here|ours?|my|mine)\b/.test(norm)) {
      const p = this.others.find((o) => o.district.orgId === previous.elsewhere);
      // "March 31, 2027?" could be about either, so it is answered for both.
      if (p) return { pack: p, by: '', both: !!previous.both || !CARRIES_ON.test(norm), here: norm, there: norm };
    }
    return null;
  };

  // Words that stand before "school" without being the name of one.
  const NOT_A_NAME = new Set(('a an the my our your their his her its this that these those any all every each both some other another different one two three same whole entire ' +
    'which what whose when where who how why no not if whether is are was were be been am do does did will would can could should has have had going get gets got go goes let lets start starts end ends open opens close closes closed cancel cancelled canceled ' +
    'in on at to for from of off out by with about after before during until till between near around into over under up down and or but so then than as there here it they we i you he she me us them ' +
    'kid kids child children son sons daughter daughters boy girl twins student students parent parents teacher teachers staff ' +
    'district districts township town city county state local area nearby neighborhood home public private charter catholic magnet virtual online remote person regular normal usual full half early late delayed special ed ' +
    'next last first second third final new old current previous best good summer winter spring fall autumn snow rain bad weather day days night morning afternoon evening noon week weekend month year today tomorrow tonight yesterday now still ' +
    'monday tuesday wednesday thursday friday saturday sunday january february march april may june july august september october november december christmas thanksgiving easter holiday holidays break recess ' +
    'school schools high middle elementary primary intermediate junior senior upper lower grade grades preschool pre k kindergarten nursery hs ms es ' +
    'lunch bus buses sports football basketball soccer band drama art music science math reading history language spanish english driver drivers driving dance test testing exam field trip trips spirit picture photo board meeting office time times hours bell schedule calendar supply supplies uniform dress code nurse health medical attendance absence absent report number phone address email website list ' +
    'back towards per please think know tell me does ' +
    'session class classes effect general total progress place nj jersey states usa america uk canada').split(' '));
  // Places that are also ordinary words. "In spring" is not a town in Texas.
  const PLAIN_WORDS = new Set('spring liberty hope person reading independence winters north south noon early central union fall columbus ball bath cook core crisp drew flint grove hardy hart lake manor mason noble ocean page perry pike pine queen rapid royal rush star tea wise wood worth 7 54 104 168 214 309'.split(' '));
  const KIND = '(?:high|middle|elementary|intermediate|primary|junior high)';

  const placesIn = new WeakMap();
  /** Every district the app can be pointed at, by the short name a parent uses. */
  function placeNames(directory) {
    let m = placesIn.get(directory);
    if (m) return m;
    m = new Map();
    for (const d of directory) {
      const n = tokens(shortenDistrict(d.n).toLowerCase()).join(' ');
      if (n.length >= 4) m.set(n, (m.get(n) || []).concat(d));
    }
    placesIn.set(directory, m);
    return m;
  }

  /**
   * A school or a town in the question that is none of this district's, or
   * null.
   *
   * "Is there school at East Brunswick High tomorrow", asked with Edison
   * chosen, was answered "Yes - Edison schools are open". True, and about
   * somebody else's children. The app has one district's calendar in front of
   * it, and nothing to say about any other.
   */
  AnswerEngine.prototype.stranger = function (norm) {
    if (!(this.pack.schools || []).length || this.matchSchool(norm).school) return null;
    if (/\b(transfer\w*|mov(e|ed|ing)|regist\w*|enrol\w*|liv(e|es|ing)|resid\w*|tuition|vs|versus|against|games?|play(s|ing)?|away)\b/.test(norm)) return null;
    const q = tokens(norm.replace(/[.']/g, '')).join(' ');
    const mine = this.ownWords();
    // Somebody's own school, spelled a letter or two out, is still theirs.
    const own = (name) => tokens(name).some((w) => mine.has(w) || (w.length >= 4 && Array.from(mine).some((m) => m.length >= 4 && editDistance(w, m, w.length >= 7 ? 2 : 1) <= (w.length >= 7 ? 2 : 1))));
    const isName = (name) => { const w = tokens(name); return w.length > 0 && !w.some((x) => NOT_A_NAME.has(x) || /^\d/.test(x)); };

    // A town: "in Metuchen", "Metuchen schools".
    const places = placeNames(this.directory || []);
    const words = q.split(' ');
    for (let i = 0; i < words.length && places.size; i++) {
      for (const n of [2, 1]) {
        const name = words.slice(i, i + n).join(' ');
        if (i + n > words.length || !places.has(name) || own(name) || words.slice(i, i + n).every((w) => NOT_A_NAME.has(w))) continue;
        const before = words[i - 1] || '', after = words.slice(i + n).join(' ');
        const asSchool = new RegExp('^(?:(?:township|twp|boro|borough|county|city|area|regional|independent|unified|public|community) )*(?:schools?|isd|usd|cisd|cusd|school district|district|academy|' + KIND + ')(?: |$)').test(after);
        const asPlace = /^(in|at|for)$/.test(before) && /^(?:$|(?:nj|on|for|today|tonight|tomorrow|this|next|is|are|open|closed|schools?|during|over|township|boro|borough|mon|tues|wednes|thurs|fri)(?: |day|$))/.test(after);
        const asked = (/^(is|are|will|was|were|did|does)$/.test(before) && /^(?:(?:township|boro|borough|county|city) )?(?:open|closed|closing|close|off|out|in|having|have|on|delayed|be)(?: |$)/.test(after)) ||
          /^(?:(?:township|boro|borough|county|city) )?(?:hours|calendar|schedule|closings?|closures?|delays?|spring break|winter break|snow days?|bell times?)(?: |$)/.test(after);
        if (!asSchool && !asPlace && !asked) continue;
        if (PLAIN_WORDS.has(name) && !/^(?:isd|usd|cisd|cusd|public schools|school district|independent school)/.test(after)) continue;
        return { name: name, found: places.get(name) };
      }
    }
    // A school by name that this district does not have.
    const m = new RegExp('\\b(?:at|in|for|does|do|is|are|will|did|when|the|of) ((?:[a-z]+ ){1,3})(?:' + KIND + '(?: school)?|academy)(?: |$)').exec(q);
    if (m) {
      const all = tokens(m[1]);
      while (all.length && NOT_A_NAME.has(all[0])) all.shift();
      const name = all.join(' ');
      if (isName(name) && !own(name)) return { name: name, found: [] };
    }
    // A town that is in no list at all.
    const t = /\b(?:school|schools|classes|closings?|closed|open|delay|snow day|off) in ((?:[a-z]+ ){0,2}?[a-z]+)(?: (?:isd|usd|township|twp|boro|borough|county|schools?|district))*(?= (?:today|tonight|tomorrow|on|this|next|for|over|during|mon|tue|wed|thu|fri)|$)/.exec(q);
    if (t) {
      const name = t[1].replace(/ (?:isd|usd|township|twp|boro|borough)$/, '');
      if (isName(name) && !own(name)) return { name: name, found: [] };
    }
    return null;
  };

  /** The words this district and its schools go by. */
  AnswerEngine.prototype.ownWords = function () {
    if (this._words) return this._words;
    const w = new Set(tokens(String((this.pack.district || {}).name || '').toLowerCase()));
    for (const s of (this.pack.schools || [])) {
      for (const t of [s.name, s.shortName].concat(s.aliases || [])) for (const x of tokens(String(t || '').toLowerCase().replace(/[.']/g, ''))) w.add(x);
    }
    for (const x of Array.from(w)) if (NOT_A_NAME.has(x)) w.delete(x);
    this._words = w;
    return w;
  };

  AnswerEngine.prototype.strangerAnswer = function (who) {
    const name = who.name.replace(/(^| )[a-z]/g, (c) => c.toUpperCase());
    const only = `I only have the calendar for ${this.districtName}, so I'd be guessing.`;
    const t = !who.found.length
      ? `${name} isn't one of the schools or towns I have for ${this.districtShort}. ${only}\nIf it's in another district, you can look for that district in Settings.`
      : who.found.length === 1
        ? `${name} is a different district from ${this.districtShort}. ${only}\nYou can choose ${who.found[0].n} in Settings.`
        : `${name} is a different district from ${this.districtShort}. ${only}\nMore than one district has that name. You can look for yours in Settings.`;
    return mk(t, 'other_district', 'not_here', [], 0.5);
  };

  AnswerEngine.prototype.answerFrom = function (there, query, today, previous) {
    let p = there.pack;
    if (!p.closings && p.alertFeedUrl) {
      // Its announcements can be read, but nobody has read them just now.
      const d = p.district || {};
      p = Object.assign({}, p, { closings: { seen: false, unread: true, where: String(d.url || '').replace(/^https?:\/\/(www\.)?/, '').replace(/\/+$/, ''),
        choose: d.shortName || d.name } });
    }
    const eng = new AnswerEngine(p, this.rules);
    const a = eng.answer(query, today, '', previous && previous.elsewhere === p.district.orgId ? previous.there || previous : previous ? { dateStart: previous.dateStart, dateEnd: previous.dateEnd, dateIsRange: previous.dateIsRange, datePhrase: previous.datePhrase, resolver: previous.resolver } : null);
    if (a.intent === 'safety' || a.intent === 'language') return a;
    const s = (p.schools || []).find((x) => x.id === (a.context || {}).schoolId);
    a.answer = `${s ? s.name + ' is' : 'Those schools are'} in ${eng.districtName}, a separate district from ${this.districtShort}.\n${a.answer}`;
    if (a.context) a.context.elsewhere = p.district.orgId;
    a.elsewhere = p.district.orgId;
    return a;
  };

  /**
   * Said with anything that calls a day open, for a district whose closings
   * cannot be seen from here.
   */
  AnswerEngine.prototype.blindNote = function () {
    if (!this.blind) return '';
    return this.blind.unread
      ? `This doesn't include emergency closings. On a bad-weather day, check ${this.blind.where}, or choose ${this.blind.choose} in Settings.`
      : `Schoolo can't see emergency closings for these schools. On a bad-weather day, check ${this.blind.where}.`;
  };

  AnswerEngine.prototype.withBlindNote = function (a, ctx) {
    if (!this.blind || ['closed', 'weekend', 'unclear_date', 'no_schedule', 'check', 'in_session'].indexOf(a.kind) >= 0) return a;
    const about = ['school_status', 'day_schedule', 'bell_times'].indexOf(a.intent) >= 0 || (a.intent === 'next_occurrence' && a.kind === 'open');
    if (!about) return a;
    // Nobody announces a snow day two weeks ahead.
    const soon = ctx.date ? dayDiff(ctx.today, ctx.date.start) <= 7 && dayDiff(ctx.today, ctx.date.end) >= 0
      : a.intent !== 'bell_times';
    if (!soon) return a;
    // "Is there a snow day tomorrow" is the one question the calendar has no
    // say in, and "No" would be a guess.
    if (a.intent !== 'bell_times' && /\b(snow\w*|weather|storm|ice|closings?|closures?|cancel\w*|called off|delay\w*)\b/.test(ctx.norm)) {
      a.answer = `I can't tell. ${this.blindNote()}\nWhat the calendar says: ${a.answer.replace(/^(?:Yes|No) - /, '')}`;
      a.kind = 'check';
      a.confidence = 0.4;
      return a;
    }
    a.answer += '\n' + this.blindNote();
    return a;
  };

  /**
   * Like containsPhrase, but lets the last word be plural. "How many late
   * starts this year" was finding no schedule kind at all, because the list
   * holds "late start" and the whole-word match stopped at the "s". Listing
   * every plural by hand is the treadmill; allowing one is not.
   */
  function containsPhrasePlural(hay, needle) {
    if (!needle) return false;
    const pat = '(?:^|[^a-z0-9])' + escapeRe(needle).replace(/\\ /g, '\\s+') +
                '(?:es|s)?(?:[^a-z0-9]|$)';
    return new RegExp(pat).test(hay);
  }

  /**
   * Squash repeated letters: "dissmisal" and "dismissal" both become
   * "dismisal". Doubled or dropped double letters are far and away the
   * commonest typo in these particular words, and a parent typing
   * "dissmisal" means exactly what a parent typing "dismissal" means.
   *
   * Only ever used as a last resort, and only on words of six letters or
   * more, because on short words it destroys meaning: "off" would squash to
   * "of", and a day off is not a day of.
   */
  function squashDoubles(s) {
    return String(s).replace(/([a-z])\1+/g, '$1');
  }

  function longestMapMatch(norm, map) {
    let best = null, bestLen = 0;
    for (const key of Object.keys(map || {})) {
      for (const w of (map[key] || [])) {
        if (String(w).length > bestLen && containsPhrasePlural(norm, String(w))) {
          best = key; bestLen = String(w).length;
        }
      }
    }
    if (best) return best;

    const squashed = squashDoubles(norm);
    for (const key of Object.keys(map || {})) {
      for (const w of (map[key] || [])) {
        const t = String(w);
        if (t.replace(/[^a-z]/g, '').length < 6) continue;
        if (t.length > bestLen && containsPhrasePlural(squashed, squashDoubles(t))) {
          best = key; bestLen = t.length;
        }
      }
    }
    return best;
  }

  AnswerEngine.prototype.resolveLevel = function (n) { return longestMapMatch(n, this.rules.levelWords); };
  AnswerEngine.prototype.resolveScheduleKind = function (n) { return longestMapMatch(n, this.rules.scheduleWords); };
  AnswerEngine.prototype.resolveBreak = function (n) { return longestMapMatch(n, this.rules.breaks); };

  // ---------------------------------------------------------------- intents

  AnswerEngine.prototype.intentScores = function (norm) {
    const toks = new Set(tokens(norm));
    const out = [];
    for (const intent of (this.rules.intents || [])) {
      // requireAny is a hard gate for intents whose patterns must be broad.
      const req = intent.requireAny || [];
      if (req.length && !req.some((r) => containsPhrase(norm, r))) {
        out.push({ id: intent.id, resolver: intent.resolver, priority: intent.priority, score: 0 });
        continue;
      }
      let score = 0;
      const kw = intent.keywords || {};
      for (const k of Object.keys(kw)) {
        if (k.indexOf(' ') >= 0) { if (containsPhrase(norm, k)) score += kw[k]; }
        else if (toks.has(k)) score += kw[k];
      }
      for (const p of (intent.patterns || [])) if (matches(norm, p)) score += 8;
      out.push({ id: intent.id, resolver: intent.resolver, priority: intent.priority, score: score });
    }
    out.sort((a, b) => (b.score - a.score) || (b.priority - a.priority));
    return out;
  };

  // ---------------------------------------------------------------- calendar

  AnswerEngine.prototype.entriesOn = function (dt, school) {
    const key = isoOf(dt);
    const sid = school ? school.id : null;
    return (this.pack.calendar || []).filter((e) => {
      const s = e.date, en = e.endDate || e.date;
      if (!(key >= s && key <= en)) return false;
      if (e.scope === 'district') return true;
      if (!sid) return false;
      return (e.schoolIds || []).indexOf(sid) >= 0;
    });
  };

  // What an alert does to a day. 'check' is a post nobody could be sure of,
  // and 'open' one that says school is on; a definite closing beats both.
  const ALERT_RANK = { closed: 5, delayed_opening: 4, early_dismissal: 3, check: 2, open: 1 };
  const postedTime = (a) => Date.parse(a.postedAt || '') || 0;

  /**
   * The live alert that decides this day, if there is one.
   * A district alert applies to everyone; a school's own alert applies only to
   * that school — Lincoln losing heat must not close Woodbrook.
   */
  AnswerEngine.prototype.alertOn = function (dt, school) {
    const key = isoOf(dt);
    const sid = school ? school.id : null;
    let best = null;
    const mine = (this.pack.alerts || [])
      .filter((a) => a.date === key && ALERT_RANK[a.kind] && (!a.schoolId || a.schoolId === sid));
    for (const a of mine) {
      if (!best || ALERT_RANK[a.kind] > ALERT_RANK[best.kind] ||
          (a.kind === best.kind && postedTime(a) > postedTime(best))) best = a;
    }

    // Closed at two o'clock, "two-hour delay" at seven, and not a word about
    // the closing. The later post is probably the right one, but "probably"
    // is not enough to send a child out of the door. Nor is a delay at seven
    // in the evening, with "we are now closed" at five the next morning.
    const later = best && best.kind !== 'open' && best.kind !== 'check' && mine.filter((a) =>
      postedTime(a) > postedTime(best) && ((a.schoolId || '') === (best.schoolId || '') || (a.schoolId || '') === sid) &&
      (best.kind === 'closed' ? a.kind === 'delayed_opening' || a.kind === 'early_dismissal' || (a.kind === 'check' && a.undo)
                              : a.kind === 'check' && !a.about))
      .sort((a, b) => postedTime(b) - postedTime(a))[0];
    return later ? Object.assign({}, later, { kind: 'check' }) : best;
  };

  /** Whether an entry counts for this school, or for the district when none is named. */
  AnswerEngine.prototype.speaksFor = function (e, school) {
    if (e.scope === 'district') return true;
    // Published school by school: with no school named, every one of them.
    if (!school) return !this.districtSchedule;
    return (e.schoolIds || []).indexOf(school.id) >= 0;
  };

  /**
   * The last day the calendar can speak for. An event counts up to the day it
   * starts: "online registration" listed until 2099 says nothing about 2099.
   */
  AnswerEngine.prototype.schoolYearEnd = function (school) {
    const key = school ? school.id : '';
    this._ends = this._ends || Object.create(null);
    if (this._ends[key] === undefined) {
      let max = '';
      for (const e of (this.pack.calendar || [])) {
        if (e.unlisted || !this.speaksFor(e, school) || (school && this.districtSchedule && e.scope !== 'district')) continue;
        const en = SCHEDULE_KINDS.indexOf(e.kind) >= 0 ? (e.endDate || e.date) : e.date;
        if (en > max) max = en;
      }
      this._ends[key] = max;
    }
    return this._ends[key];
  };

  const FEW = '(?:seniors?|juniors?|freshm[ae]n|sophomores?|grades?\\s+(?:pre-?k|k|\\d+)(?!\\s*(?:-|\\u2013|to|through)\\s*\\d)|\\d+(?:st|nd|rd|th)|kindergarten\\w*|pre-?k\\w*|preschool\\w*|new\\s+students?|elementary|middle|high)';
  // "Last Day of School for Seniors" is not the last day of school. "Last Day
  // of School - 8th Grade Graduation" is, and so is "First Day of School for
  // Grades 1-12".
  const FEW_LAST = new RegExp('\\b' + FEW + "\\b.*\\blast\\b|\\b(?:for|only)\\b.*\\b" + FEW + '\\b|\\b' + FEW + '\\s+only\\b', 'i');
  const FEW_FIRST = new RegExp('\\b' + FEW + '\\b', 'i');
  const NOT_THE_YEAR = /\b(before|after|until|camp|program|summer (school|session|program|classes)|esy|extended|adult|evening|night|dance|music|religious|driver\w*|ged|esl)\b|\b(school|classes) (lunch(es)?|pictures?|photos?|library|store|spirit|supplies)\b/i;

  /**
   * An entry that is one end of the school year: 'first' or 'last', with
   * '-some' when it is only for some of the students, or ''. By its title:
   * "Last Day of School - Early Dismissal" is an early dismissal by kind, and
   * still the last day. And only at the time of year for it.
   */
  function yearEdge(e) {
    const t = String(e.title || ''), m = +e.date.slice(5, 7);
    if (NOT_THE_YEAR.test(t)) return '';
    if (m >= 7 && m <= 10 && (e.kind === 'first_day' || /\bfirst\s+(student\s+)?day\s+(of\s+(the\s+)?(school|classes)|for\s+(all\s+)?students)\b|^\W*schools?\s+opens?\W*$/i.test(t))) {
      return FEW_FIRST.test(t) ? 'first-some' : 'first';
    }
    if (m >= 4 && m <= 7 && (e.kind === 'last_day' || /\blast\s+(student\s+)?day\s+(of\s+(the\s+)?(school|classes)|for\s+(all\s+)?students)\b|\bsummer\s+(break|vacation|recess)\b/i.test(t))) {
      return FEW_LAST.test(t) ? 'last-some' : 'last';
    }
    return '';
  }

  /**
   * Why a weekday falls outside the school year, or ''. A board meeting in
   * July does not make July a month with school in it, and one in late June
   * does not say that school is still in.
   */
  AnswerEngine.prototype.outOfSeason = function (dt, school) {
    const m = dt.getUTCMonth() + 1, y = m >= 7 ? dt.getUTCFullYear() : dt.getUTCFullYear() - 1;
    const key = isoOf(dt), from = `${y}-07-01`, to = `${y + 1}-06-30`;
    this._seasons = this._seasons || Object.create(null);
    const id = `${y}|${school ? school.id : ''}`;
    if (!this._seasons[id]) {
      // `some` is the first day that is anybody's, `sure` the last one in
      // spring that the calendar says anything about.
      const s = { first: '', some: '', last: '', sure: `${y + 1}-05-25`, begun: '' };
      for (const e of (this.pack.calendar || [])) {
        if (e.date < from || e.date > to || !this.speaksFor(e, school)) continue;
        const end = e.endDate || e.date, edge = yearEdge(e);
        if (SCHEDULE_KINDS.indexOf(e.kind) >= 0 && end > s.sure && end <= to) s.sure = end;
        // A half day is a day with school. Labor Day says nothing.
        if (['early_dismissal', 'single_session', 'delayed_opening'].indexOf(e.kind) >= 0 && (!s.begun || e.date < s.begun)) s.begun = e.date;
        if (edge === 'first' && (!s.first || e.date < s.first)) s.first = e.date;
        if (edge.indexOf('first') === 0 && (!s.some || e.date < s.some)) s.some = e.date;
        if (edge === 'last' && end > s.last) s.last = /\bsummer\b/i.test(e.title) ? e.date : end;
      }
      this._seasons[id] = s;
    }
    const s = this._seasons[id];
    if (s.last && key > s.last) return 'after the last day of school';
    if (s.some && key < s.some) return 'before the first day of school';
    if (s.first && key < s.first) return 'before the first day of school for everybody';
    if (!s.some && m === 9 && key <= `${y}-09-10` && (!s.begun || key < s.begun)) return 'early in September, and the calendar lists no first day of school';
    if (!s.some && (m === 7 || m === 8)) return 'in the summer, and the calendar lists no first day of school yet';
    if (!s.last && key > s.sure) return 'late in the school year, and the calendar lists no last day of school';
    return '';
  };

  /**
   * closed | early_dismissal | delayed_opening | regular | weekend | unknown,
   * or 'check': something is on the calendar or in the feed that may mean no
   * school, and the app cannot tell. It says so. A wrong "open" sends a child
   * to a locked building.
   */
  const EVERY_SCHOOL = /\ball (?:of )?(?:(?:our|the|edison|district|township|public) )*(?:schools|students)\b|\bdistrict-?\s?wide\b/i;

  AnswerEngine.prototype.dayInfo = function (dt, school) {
    const wd = weekday(dt);
    if (wd === 0 || wd === 6) return { kind: 'weekend', reason: '', entry: null, alert: null };

    // A live alert outranks the published calendar: a snow closing is exactly
    // the case where the calendar says "normal full day" and is wrong.
    const al = this.alertOn(dt, school);
    if (al) {
      let reason = al.text || '';
      if (reason.length > 160) reason = reason.slice(0, 157) + '...';
      const cal = this.calendarInfo(dt, school), day = { kind: al.kind, reason: reason, entry: null, alert: al };
      const off = cal.kind === 'closed' && !!cal.entry;
      if (al.kind === 'closed') return day;
      // "March 4 is a Single Session Day", on the district's feed, and the
      // calendar has it for the elementary schools only.
      if (al.kind === 'early_dismissal' && !al.schoolId && cal.kind === 'regular' && !EVERY_SCHOOL.test(al.full || al.text || '') &&
          (this.pack.calendar || []).some((e) => e.scope !== 'district' && e.date <= isoOf(dt) && (e.endDate || e.date) >= isoOf(dt) && (e.kind === 'early_dismissal' || e.kind === 'single_session'))) {
        day.kind = 'check';
        return day;
      }
      // "Schools will reopen on Thursday", and Thursday is a half day.
      if (al.kind === 'open' && al.again && (cal.kind === 'early_dismissal' || cal.kind === 'delayed_opening')) return cal;
      if (al.kind === 'check') {
        // "Offices will be closed Monday", on a holiday: still a day off. And
        // "elementary schools dismiss early on Thursday" is no news on a day
        // the calendar already has that way, school by school.
        if (off && !al.undo) return cal;
        const same = al.about && (this.pack.calendar || []).some((e) => e.date <= isoOf(dt) && (e.endDate || e.date) >= isoOf(dt) &&
          (e.kind === al.about || (al.about === 'early_dismissal' && e.kind === 'single_session') || (al.about === 'closed' && OFF_KINDS.indexOf(e.kind) >= 0)));
        return same ? cal : day;
      }
      // "Schools will be open Monday" on a Monday the calendar has off, or a
      // delay on one: a make-up day, or a post about something else. Not the
      // app's to settle.
      if (al.kind === 'open' ? cal.kind !== 'regular' && cal.kind !== 'unknown' && !cal.elsewhere : off) day.kind = 'check';
      else if (al.kind === 'open') { day.kind = 'regular'; day.reason = ''; }
      else {
        // A two-hour delay in the morning, "now dismissing early at 1" by
        // noon. Or a delay on a day that was a half day already.
        const pair = al.kind === 'delayed_opening' ? 'early_dismissal' : 'delayed_opening';
        const two = (this.pack.alerts || []).filter((a) => a.kind === pair && a.date === isoOf(dt) && (!a.schoolId || (school && a.schoolId === school.id)))
          .sort((a, b) => postedTime(b) - postedTime(a))[0];
        if (two) { day.also = pair; day.reason = `${terminated(reason)} Also: ${two.text}`; }
        else if (cal.kind === pair) { day.also = pair; day.reason = `${terminated(reason)} The calendar also lists "${cal.reason}" that day`; }
      }
      return day;
    }
    const cal = this.calendarInfo(dt, school);
    const back = OPEN_KINDS.indexOf(cal.kind) >= 0 && this.notBackYet(dt, school);
    return back ? { kind: 'check', reason: back.text, entry: null, alert: back } : cal;
  };

  /**
   * "Schools will reopen on Thursday", posted on the Tuesday they were
   * closed. Nobody has said that Wednesday is off, and it is not a day to call
   * open: it lies between a day off and the day they are back.
   */
  AnswerEngine.prototype.notBackYet = function (dt, school) {
    const sid = school ? school.id : null;
    return (this.pack.alerts || []).filter((a) => a.kind === 'open' && a.again && a.date > isoOf(dt) && dayDiff(dt, fromISO(a.date)) <= 7 && (!a.schoolId || a.schoolId === sid)).find((a) => {
      const posted = Date.parse(a.postedAt || '');
      if (isNaN(posted)) return false;
      // The last school day before the post went up, or the day it did.
      let from = dayIn(this.tz, new Date(posted));
      while (weekday(from) % 6 === 0) from = addDays(from, -1);
      for (let d = addDays(dt, -1); d >= from; d = addDays(d, -1)) {
        if (weekday(d) % 6 === 0) continue;
        const al = this.alertOn(d, school);
        if ((al ? al.kind : this.calendarInfo(d, school).kind) === 'closed') return true;
      }
      return false;
    }) || null;
  };

  /**
   * The first day this calendar can speak for. A district read live has
   * nothing from before the day it was read, and "yes, open" about a holiday
   * last month is as wrong as one about next month.
   */
  AnswerEngine.prototype.calendarStart = function (school) {
    const key = school && !this.districtSchedule ? school.id : '';
    this._starts = this._starts || Object.create(null);
    if (this._starts[key] === undefined) {
      let min = '';
      for (const e of (this.pack.calendar || [])) {
        if (this.districtSchedule ? e.scope !== 'district' : !this.speaksFor(e, school)) continue;
        if (!min || e.date < min) min = e.date;
      }
      const made = Date.parse(this.pack.generatedAt || '');
      const day = isNaN(made) ? '' : isoOf(dayIn(this.tz, new Date(made)));
      // What a feed read for the first time could not know: see district.js.
      const from = min && day ? (day < min ? day : min) : min;
      this._starts[key] = this.pack.since && this.pack.since > from ? this.pack.since : from;
    }
    return this._starts[key];
  };

  /** What the published calendar alone says about a weekday. */
  AnswerEngine.prototype.calendarInfo = function (dt, school) {
    const es = this.entriesOn(dt, school);
    const pick = (kinds) => es.find((e) => kinds.indexOf(e.kind) >= 0);
    const none = (kind, reason) => ({ kind: kind, reason: reason, entry: null, alert: null });

    let e = pick(['closed', 'break']) || pick(['no_school_students']);
    if (e) {
      // "Spring Break", and on its first day "Snow Make-Up Day - School in
      // Session". Or "Early Dismissal" on the day that "Winter Break" begins.
      const open = es.find((x) => x !== e && this.openDay && this.openDay.test(String(x.rawTitle || x.title || '')));
      const half = !open && e.kind === 'break' && e.date === isoOf(dt) && es.find((x) => (x.kind === 'early_dismissal' || x.kind === 'single_session') && x.scope === e.scope);
      if (open || half) return { kind: 'check', reason: `${e.title}. Also listed: ${(open || half).title}`, entry: e, alert: null };
      return { kind: 'closed', reason: e.title, entry: e, alert: null };
    }
    e = pick(['early_dismissal', 'single_session']);
    if (e) return { kind: 'early_dismissal', reason: e.title, entry: e, alert: null };
    e = pick(['delayed_opening']);
    if (e) return { kind: 'delayed_opening', reason: e.title, entry: e, alert: null };
    e = pick(['check']);
    // "Snow Make-Up Day - School in Session" may be a day off or not. Where
    // that is all there is, it says that there is school.
    if (e && this.openDay && es.every((x) => x.kind !== 'check' || this.openDay.test(String(x.rawTitle || x.title || '')))) e = null;
    if (e) return { kind: 'check', reason: e.title, entry: e, alert: null };

    // Nothing is listed. That means a normal day only where somebody lists
    // the days that are not.
    if (!this.publishesSchoolSchedule) return none('unknown', 'no school-day calendar is published');
    const others = this.closedElsewhere(dt, school);
    if (others) return others;
    if (!this.districtSchedule) {
      if (school && !this.schoolsWithSchedule.has(school.id)) {
        return none('unknown', "this school's calendar lists no days off");
      }
      if (!school && (this.pack.schools || []).some((s) => !this.schoolsWithSchedule.has(s.id))) {
        return none('unknown', 'each school publishes its own days off, so choose your school in Settings');
      }
    }
    if (school && (this.pack.unread || []).indexOf(school.id) >= 0) {
      return none('unknown', "this school's own calendar could not be read");
    }

    const end = this.schoolYearEnd(school);
    if (end && isoOf(dt) > end) return none('unknown', 'after the published school year');
    const start = this.calendarStart(school);
    if (start && isoOf(dt) < start) return none('unknown', 'before my calendar starts');
    const season = this.outOfSeason(dt, school);
    if (season) return none('unknown', season);
    return none('regular', '');
  };

  /**
   * Most of the other schools closed, on a day that neither the district nor
   * this one says anything about. A closing for the whole district looks like
   * that, and so does one that has nothing to do with this school, so it is
   * neither "closed" nor "open". One or two out of many is theirs alone, and
   * null.
   */
  AnswerEngine.prototype.closedElsewhere = function (dt, school) {
    const key = isoOf(dt), off = new Set();
    let entry = null;
    for (const e of (this.pack.calendar || [])) {
      if (OFF_KINDS.indexOf(e.kind) < 0) continue;
      if (e.scope === 'district' || key < e.date || key > (e.endDate || e.date)) continue;
      for (const id of (e.schoolIds || [])) off.add(id);
      entry = entry || e;
    }
    if (school) off.delete(school.id);
    const schools = this.pack.schools || [];
    const names = schools.filter((s) => off.has(s.id)).map((s) => s.shortName || s.name);
    // Where the district lists days off itself, its silence counts for
    // something, and it takes most of its schools to outweigh it.
    const known = schools.filter((s) => (this.districtSchedule || this.schoolsWithSchedule.has(s.id)) && !(school && s.id === school.id)).length;
    if (!names.length || names.length * 2 < known || (names.length < 2 && (known > 1 || this.districtSchedule))) return null;
    // No school named, and every one of them is closed.
    if (!school && names.length === schools.length) return { kind: 'closed', reason: entry.title, entry: entry, alert: null };
    return { kind: 'check', reason: entry.title, entry: entry, alert: null, elsewhere: listNames(names) };
  };

  function listNames(names) {
    if (names.length > 3) return `${names.slice(0, 2).join(', ')} and ${names.length - 2} other schools`;
    return names.length > 1 ? `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]}` : names[0];
  }

  const OPEN_KINDS = ['regular', 'early_dismissal', 'delayed_opening'];

  /** What the calendar page and the home screen call a day. */
  function dayLabel(info) {
    const kind = info.kind;
    return kind === 'closed' ? 'No school'
      : kind === 'early_dismissal' ? 'Early dismissal'
      : kind === 'delayed_opening' ? 'Delayed opening'
      : inSession(info) ? 'School is open - check the time'
      : kind === 'check' ? 'May be a day off - check with the district'
      : kind === 'weekend' ? 'Weekend'
      : kind === 'unknown' ? 'Not on the published calendar'
      : 'Normal full day';
  }

  /**
   * The next day students are in school, from `from` on, and the weekdays off
   * that were passed over on the way. Null when the calendar runs out first.
   */
  AnswerEngine.prototype.nextOpenDay = function (from, school) {
    const off = [];
    for (let i = 0; i < 150; i++) {
      const d = addDays(from, i);
      const info = this.dayInfo(d, school);
      if (info.kind === 'unknown') return null;
      if (OPEN_KINDS.indexOf(info.kind) >= 0 || inSession(info)) return { date: d, info: info, off: off };
      if (info.kind !== 'weekend') off.push({ date: d, info: info });
    }
    return null;
  };

  /**
   * A question that names no school, on a day that is different at some of
   * them. Conference half days are the usual one: every elementary school
   * goes home early and the high schools do not.
   *
   * Returns { info } when the question names a level and the whole of it
   * agrees, { note } when only some schools differ, or {}.
   */
  AnswerEngine.prototype.someSchools = function (dt, ctx) {
    if (ctx.school) return {};
    const all = this.pack.schools || [];
    const odd = all.map((s) => ({ s: s, info: this.dayInfo(dt, s) }))
      .filter((x) => ['closed', 'early_dismissal', 'delayed_opening', 'check'].indexOf(x.info.kind) >= 0);
    if (!odd.length) return {};
    if (ctx.level) {
      const mine = all.filter((s) => s.level === ctx.level);
      const hit = odd.filter((x) => x.s.level === ctx.level);
      if (!hit.length) return {};
      if (hit.length === mine.length && hit.every((x) => x.info.kind === hit[0].info.kind)) return { info: hit[0].info };
    }
    const lines = [];
    for (const k of ['closed', 'delayed_opening', 'early_dismissal', 'check']) {
      const those = odd.filter((x) => x.info.kind === k).map((x) => x.s);
      if (!those.length) continue;
      const names = [];
      for (const lvl of those.map((s) => s.level).filter((l, i, a) => a.indexOf(l) === i)) {
        const here = those.filter((s) => s.level === lvl);
        if (here.length === all.filter((s) => s.level === lvl).length) names.push(levelLabel(lvl, this.levelLabels));
        else for (const s of here) names.push(s.shortName || s.name);
      }
      const what = k === 'closed' ? 'Closed' : k === 'delayed_opening' ? 'Delayed opening' : k === 'check' ? (odd.filter((x) => x.info.kind === k).every((x) => inSession(x.info)) ? 'There is school, but check the time' : 'Check with the district') : 'Early dismissal';
      lines.push(names.join('') ? `${what}: ${names.join(', ')}.` : `${what} at one of them.`);
    }
    return { note: '\nNot every school is the same that day. ' + lines.join(' '), lines: lines.join(' ') };
  };

  // ---------------------------------------------------------------- bells

  // Only the three levels every district has. Anything else - a preschool,
  // an academy, a career centre - is named by the district itself and comes
  // from its own information file, because no fixed list could hold them.
  const LEVEL_LABELS = {
    elementary: 'Elementary schools',
    middle: 'Middle schools',
    high: 'High schools'
  };
  const titleCase = (s) => String(s || '').replace(/[_-]+/g, ' ')
    .replace(/(^|\s)([a-z])/g, (m, a, b) => a + b.toUpperCase());
  const levelLabel = (l, labels) => (labels && labels[l]) || LEVEL_LABELS[l] || titleCase(l);

  const NUMBER_WORDS = { a: 1, an: 1, one: 1, two: 2, three: 3, four: 4, half: 0.5, fifteen: 15, thirty: 30, forty: 40, sixty: 60, ninety: 90 };
  const LENGTH = /\b(\d{1,3}(?:\.\d)?|one|two|three|four|fifteen|thirty|forty|sixty|ninety|half(?:[\s-]+an)?|an?)([\s-]+and[\s-]+a[\s-]+half)?[\s-]*(?:\(\d{1,3}\)[\s-]*)?(hours?|hrs?|minutes?|mins?)\b\.?(\s+and\s+a\s+half)?(?:,?\s+(?:and\s+)?(\d{1,2}|fifteen|thirty|forty)[\s-]*(?:minutes?|mins?)\b)?/g;

  /**
   * How long a delay is, in minutes, from what the district wrote. 0 when it
   * does not say, and -1 when it gives more than one length.
   */
  function delayMinutes(text, early) {
    const t = String(text || '').toLowerCase()
      .replace(/(\d)[\s-]*(?:½|[\s-]1\s*\/\s*2(?!\d))/g, '$1.5').replace(/½|(^|[^\d.])1\s*\/\s*2(?!\d)/g, '$1 0.5 ');
    const said = { delay: [], late: [] };
    let m;
    LENGTH.lastIndex = 0;
    while ((m = LENGTH.exec(t))) {
      // The nearest of the words that make it the length of a delay, and not
      // of something else. A delay counts for more than something "late",
      // which may be the buses.
      const after = (early ? /\b(early|earlier|before)/ : /\b(delay|late)/).exec(t.slice(m.index + m[0].length, m.index + m[0].length + 30).split(/[.;!\n]/)[0]);
      const before = early ? null : /.*\b(delay|late)/.exec(t.slice(Math.max(0, m.index - 25), m.index).split(/[.;,!\n]/).pop());
      const word = (after || before || [])[1];
      if (!word) continue;
      const first = m[1].split(/[\s-]/)[0], num = (w) => (w in NUMBER_WORDS ? NUMBER_WORDS[w] : +w);
      let n = num(first) + (m[2] || m[4] ? 0.5 : 0);
      if (m[3].charAt(0) === 'h') n *= 60;
      n = Math.round(n + (m[5] ? num(m[5]) : 0));
      const list = early ? said.delay : said[word];
      if (n && list.indexOf(n) < 0) list.push(n);
    }
    const all = said.delay.length ? said.delay : said.late;
    return all.length > 1 ? -1 : all[0] || 0;
  }

  /** "two-hour", "90-minute". */
  function delayWords(minutes) {
    const h = minutes / 60;
    return h === 1 ? 'one-hour' : h === 2 ? 'two-hour' : h === 3 ? 'three-hour' : `${minutes}-minute`;
  }

  /** How late the published delayed times start, in minutes. */
  AnswerEngine.prototype.publishedDelay = function () {
    const at = (t) => { const m = /^(\d{1,2}):(\d{2})$/.exec(t || ''); return m ? +m[1] * 60 + +m[2] : 0; };
    for (const b of (this.pack.bells || [])) {
      const d = at((b.delayed || {}).start) - at((b.regular || {}).start);
      if ((b.delayed || {}).start && (b.regular || {}).start && d > 0) return d;
    }
    return 0;
  };

  /**
   * '' when the published delayed times fit this delay. Otherwise what to say
   * in their place: they are for one length of delay, and a 90-minute one
   * does not start when they say.
   */
  AnswerEngine.prototype.otherDelay = function (info, level) {
    if (!info || (info.kind !== 'delayed_opening' && info.kind !== 'early_dismissal')) return '';
    if (info.also) return 'The published times are for a delayed opening or an early dismissal, not for both on one day, so check with the district.';
    const text = (info.alert && (info.alert.full || info.alert.text)) || info.reason;
    if (info.alert && this.otherTimes(text, info.kind, level)) return 'The announcement gives times of its own, so go by those.';
    if (info.kind === 'early_dismissal') {
      // "Dismissing one hour early", where the published times are two.
      const by = delayMinutes(text, true), at = (t) => +String(t).slice(0, 2) * 60 + +String(t).slice(3, 5);
      const same = !by || (this.pack.bells || []).every((b) => !(b.early || {}).end || !(b.regular || {}).end || at(b.regular.end) - at(b.early.end) === by);
      return same ? '' : 'The published times are for the usual early dismissal, so I don\'t have the times for this one.';
    }
    const said = delayMinutes(text), usual = this.publishedDelay();
    if (!usual || !said || said === usual) return '';
    return said < 0
      ? 'The announcement gives more than one length of delay, so check it for the times.' : `The published times are for a ${delayWords(usual)} delay, so I don't have the times for this one.`;
  };

  /**
   * Whether an announcement names a time of day that the published hours for
   * such a day do not. "All schools dismiss at 1:00", where the high schools
   * would on such a day and the elementary schools an hour later, is another
   * time for the elementary schools.
   */
  AnswerEngine.prototype.otherTimes = function (text, kind, level) {
    const field = kind === 'delayed_opening' ? 'delayed' : 'early', known = new Set(), said = new Set();
    const clock = (at) => { const m = /^(\d{1,2}):(\d{2})$/.exec(at || ''); return m ? `${(+m[1] + 11) % 12 + 1}:${m[2]}` : ''; };
    const mine = new Set((this.pack.bells || []).filter((b) => !level || b.level === level).map((b) => clock((b[field] || {})[field === 'early' ? 'end' : 'start'])).filter(Boolean));
    for (const b of (this.pack.bells || [])) {
      for (const at of [(b[field] || {}).start, (b[field] || {}).end]) if (clock(at)) known.add(clock(at));
    }
    if (!known.size) return false;
    const re = /\b(1[0-2]|0?[1-9])(?::([0-5]\d))?\s*(?:a\.?m\b|p\.?m\b)|\b(1[0-2]|0?[1-9]):([0-5]\d)\b|\bat (1[0-2]|[1-9])\b(?![:/\d]| *-? *(?:schools|hours?|percent|of\b))|\bnoon\b/gi;
    let m;
    while ((m = re.exec(text)) !== null) {
      // "Posted at 5:30 AM", "we will update you by 6 a.m."
      if (/\b(posted|updated?|as of|by|before|doors|breakfast|lunch|care|sent|until)\b[^.;,]{0,12}$/i.test(text.slice(Math.max(0, m.index - 24), m.index))) continue;
      said.add(`${+(m[1] || m[3] || m[5] || 12)}:${m[2] || m[4] || '00'}`);
    }
    if ([...said].some((t) => !known.has(t))) return true;
    return said.size > 0 && [...mine].some((t) => !said.has(t));
  };

  const bellField = (dayKind) => (dayKind === 'delayed_opening' ? 'delayed'
    : dayKind === 'early_dismissal' ? 'early' : 'regular');

  /** One school's own hours, or its level's where that is how they are kept. */
  AnswerEngine.prototype.bellFor = function (school, level) {
    const bells = this.pack.bells || [];
    if (this.schoolBells) return school ? bells.find((b) => b.schoolId === school.id) || null : null;
    return bells.find((b) => b.level === (level || (school && school.level))) || null;
  };

  AnswerEngine.prototype.schoolBellLines = function (ctx, dayKind, info) {
    const field = bellField(dayKind), lines = [];
    for (const s of (this.pack.schools || [])) {
      if (ctx.school ? s.id !== ctx.school.id : (ctx.levels || [ctx.level]).filter(Boolean).length && (ctx.levels || [ctx.level]).indexOf(s.level) < 0) continue;
      const b = this.bellFor(s);
      let at = field;
      if (!ctx.school && ctx.date && !ctx.date.isRange) {
        // Every school on one line each, so each has its own kind of day.
        const day = this.dayInfo(ctx.date.start, s);
        if (day.kind === 'closed' || day.kind === 'check') { lines.push(`${s.shortName}: ${day.kind === 'closed' ? 'closed' : inSession(day) ? 'there is school, but check the time with the school' : 'check with the school'}.`); continue; }
        at = bellField(day.kind);
      }
      const span = b && b[at];
      if (!span || !span.start) {
        const day = at !== 'early' ? null : ctx.date && !ctx.date.isRange ? this.dayInfo(ctx.date.start, s) : info;
        const end = day && day.entry && day.entry.endTime;
        if (end) lines.push(`${s.shortName}: lets out at ${time12(end)}, the time on the district calendar.`);
        else if (day && ctx.school) lines.push(`The district calendar gives no time for it, and ${s.name} hasn't published its hours, so check with the school.`);
        continue;
      }
      lines.push(`${s.shortName}: ${time12(span.start)} to ${time12(span.end)}`);
      if (!ctx.school) continue;
      if (b.arrive && b.arrive[field]) lines.push(`Students arrive by ${time12(b.arrive[field])}.`);
      if (b.note) lines.push(b.note);
    }
    return lines.join('\n');
  };

  AnswerEngine.prototype.bellLines = function (ctx, dayKind, info) {
    const other = this.otherDelay(info, ctx.level || (ctx.school && ctx.school.level));
    if (other) return other;
    if (this.schoolBells) return this.schoolBellLines(ctx, dayKind, info);
    let levels;
    if (ctx.levels) levels = ctx.levels;
    else if (ctx.level) levels = [ctx.level];
    else if (ctx.school) levels = [ctx.school.level];
    else levels = ['elementary', 'middle', 'high'];

    const field = dayKind === 'delayed_opening' ? 'delayed'
                : dayKind === 'early_dismissal' ? 'early' : 'regular';

    const lines = [];
    for (const lvl of levels) {
      for (const b of (this.pack.bells || [])) {
        if (b.level !== lvl) continue;
        const span = b[field];
        if (!span || !span.start) continue;
        const line = `${levelLabel(lvl, this.levelLabels)}: ${time12(span.start)} to ${time12(span.end)}`;
        if (lines.indexOf(line) < 0) lines.push(line);
      }
    }
    return lines.join('\n');
  };

  // ---------------------------------------------------------------- retrieval

  // The kinds of entry that make a calendar a school calendar rather than a
  // list of events. Mirrors AnswerEngine.scheduleKinds in the iPhone app.
  const SCHEDULE_KINDS = ['closed', 'break', 'early_dismissal', 'single_session',
                          'delayed_opening', 'no_school_students', 'first_day', 'last_day'];
  // The kinds that say there is no school. A calendar without one of them has
  // not said which days are off, so it cannot say that the others are not.
  const OFF_KINDS = ['closed', 'break', 'no_school_students'];

  const STOP = new Set(('what when where who how why is are do does did the a an my our i we you to for of in on at ' +
    'it its be can could should would will there their and or if about from me kid kids child children son daughter ' +
    'school schools district please tell').split(' '));

  AnswerEngine.prototype.factMatches = function (terms, school, requireTags, top) {
    const facts = this.pack.facts || [];
    if (!facts.length || !terms.length) return [];
    requireTags = requireTags || [];
    top = top || 3;

    if (!this._docs) {
      const df = Object.create(null);
      const docs = facts.map((f) => {
        const title = (f.title || '').toLowerCase();
        const tags = (f.tags || []).join(' ').toLowerCase();
        const bag = Object.create(null);
        for (const t of tokens(`${title} ${(f.text || '').toLowerCase()} ${tags}`)) {
          bag[t] = (bag[t] || 0) + 1;
        }
        for (const k in bag) df[k] = (df[k] || 0) + 1;
        return { fact: f, title: title, tags: tags, bag: bag };
      });
      this._docs = docs;
      this._df = df;
    }
    const docs = this._docs, df = this._df, N = docs.length;
    const sid = school ? school.id : null;

    const scored = [];
    for (const d of docs) {
      if (requireTags.length && !requireTags.some((rt) => d.tags.indexOf(rt) >= 0)) continue;
      let score = 0;
      for (const t of terms) {
        const tf = d.bag[t] || 0;
        if (!tf) continue;
        const n = df[t] || 1;
        const idf = Math.log(1 + (N - n + 0.5) / (n + 0.5));
        score += idf * (tf / (tf + 1.5));
        if (containsPhrase(d.title, t)) score += idf * 1.2;
        if (containsPhrase(d.tags, t)) score += idf * 1.0;
      }
      if (score <= 0) continue;

      // A question about one school is answered from that school's page or a
      // district-wide one, never from a different school's. Lincoln has no
      // attendance page, and a mere score penalty let JMI's page win, handing
      // a Lincoln parent JMI's attendance email.
      const fsid = d.fact.schoolId || '';
      if (sid) {
        if (fsid === sid) score *= 2.2;
        else if (fsid) continue;
      } else if (fsid) score *= 0.7;

      // Staff pages (payroll, certification, tuition reimbursement) are in the
      // pack so the app covers everything the district publishes, but a
      // parent's question should not be answered from one unless they clearly
      // asked about it. If the query terms overlap the page's own title, the
      // penalty lifts.
      if (d.fact.audience === 'staff') {
        const deliberate = terms.some((t) => containsPhrase(d.title, t));
        if (!deliberate) score *= 0.2;
      }

      scored.push({ fact: d.fact, score: score });
    }
    scored.sort((a, b) => b.score - a.score);
    return scored.slice(0, top);
  };

  AnswerEngine.prototype.factExcerpt = function (fact, terms, maxChars) {
    maxChars = maxChars || 420;
    const lines = String(fact.text || '').split('\n').map((l) => l.trim()).filter(Boolean);
    if (!lines.length) return '';

    const scored = lines.map((line, i) => {
      const l = line.toLowerCase();
      let hits = terms.reduce((n, t) => n + (containsPhrase(l, t) ? 1 : 0), 0);
      if (/\d{3}[-.\s]\d{3}[-.\s]\d{4}/.test(l)) hits += 2;
      if (/@[a-z0-9.\-]+\.[a-z]{2,}/.test(l)) hits += 1;
      return { i: i, hits: hits, line: line };
    });

    let keep = scored.filter((s) => s.hits > 0).sort((a, b) => b.hits - a.hits).slice(0, 6);
    if (!keep.length) keep = scored.slice(0, 4);
    keep.sort((a, b) => a.i - b.i);

    let out = '';
    for (const k of keep) {
      const next = out ? out + '\n' + k.line : k.line;
      if (next.length > maxChars) break;
      out = next;
    }
    return out || lines[0];
  };

  // ---------------------------------------------------------------- answers

  function mk(text, intent, kind, sources, confidence, schoolId) {
    const seen = Object.create(null);
    const uniq = (sources || []).filter((s) => s && !seen[s] && (seen[s] = true));
    return {
      answer: text, intent: intent, kind: kind, sources: uniq,
      confidence: confidence === undefined ? 0.8 : confidence,
      schoolId: schoolId || ''
    };
  }


  /**
   * Did the question name a particular day we failed to work out?
   *
   * "Is there school on christmas eve" used to answer "yes, open on Monday
   * November 23" — the words were not understood, the date quietly fell back
   * to today, and the answer was confidently wrong about a day the district
   * is closed. Saying "I'm not sure which day you mean" is far better.
   */
  AnswerEngine.prototype.asksAboutSomeOtherDay = function (norm) {
    return (this.rules.dayHints || []).some((h) => norm.indexOf(String(h)) >= 0);
  };

  /**
   * Is the question "how many of them are there?" rather than "is it one
   * today?" — and does it span the year rather than a day?
   *
   * "How many early dismissal days are in this school year" used to score
   * highest on day_schedule (on the words "early" and "dismissal"), find no
   * date, quietly fall back to today and answer "Saturday, November 21, 2026
   * is a Saturday - no school." Confidently wrong, and about the wrong
   * question. Counting and enumerating are never about a single day.
   */
  const COUNTING_RE = /(?:^|[^a-z0-9])(how many|how much|how often|number of|count of)(?:[^a-z0-9]|$)/;
  const SPAN_RE = /(?:^|[^a-z0-9])(this (school )?year|the (school )?year|whole year|rest of the|all year|left|remaining)(?:[^a-z0-9]|$)/;
  const ENUMERATE_RE = /(?:^|[^a-z0-9])(list|every|all the|all of the)(?:[^a-z0-9]|$)/;

  AnswerEngine.prototype.asksForCount = function (norm) {
    return COUNTING_RE.test(norm);
  };

  AnswerEngine.prototype.asksForAll = function (norm) {
    return COUNTING_RE.test(norm) || ENUMERATE_RE.test(norm) || SPAN_RE.test(norm);
  };

  // Resolvers that answer about one day. Any of these reached by a counting
  // question is a routing mistake.
  const ONE_DAY_RESOLVERS = ['school_status', 'day_schedule', 'bell_times', 'fact_search'];
  const MULTI_DAY_SUBJECT =
    /(?:^|[^a-z0-9])(days? off|holidays?|closings?|closures?|no school|half days?|early dismissals?|single sessions?|late starts?|delayed openings?|snow days?)(?:[^a-z0-9]|$)/;

  /**
   * What to say when the district simply has not published the thing being
   * asked about. Naming the district makes clear it is them and not the app,
   * and the link is where the answer actually lives.
   */
  AnswerEngine.prototype.noScheduleAnswer = function (intent) {
    let t = `${this.districtShort} publishes events to its calendar but not its ` +
            'school-day schedule, so I don\'t know its closings, breaks or early dismissals.';
    if (this.urls.calendar) {
      t += '\n\nThose are usually on the district\'s own calendar page.';
    }
    return mk(t, intent, 'no_schedule', [this.urls.calendar, this.urls.site], 0.6);
  };

  /** There is school, and something on the calendar about the time. */
  const inSession = (info) => !!info && info.kind === 'check' && !info.alert && !!info.entry && !!info.entry.say;

  /** For a day that may be off: what was found, and where to make sure. */
  AnswerEngine.prototype.checkAnswer = function (info, date, label, isAre, intent, src) {
    const school = isAre === 'is';
    const t = info.entry && info.entry.say && !info.alert ? info.entry.say
      : info.alert
      ? `I can't tell whether ${label} ${isAre} open on ${dateLong(date)}. ` +
        `This announcement may be about that day: "${terminated(info.reason)}" Check with the district to be sure.`
      : info.elsewhere
      ? `I can't tell whether ${label} ${isAre} open on ${dateLong(date)}. ` +
        `${info.elsewhere} ${/ and /.test(info.elsewhere) ? 'list' : 'lists'} "${info.reason}" as a day off, and ` +
        (school ? "this school's own calendar doesn't mention it. Check with the school to be sure."
                : "not every school's calendar does. Choose your school in Settings, or check with the district.")
      : `I can't tell whether ${label} ${isAre} open on ${dateLong(date)}. ` +
        (info.entry && info.entry.unlisted
          ? `It is ${info.reason}, when most schools are off, and the calendar doesn't mention it. Check with the district to be sure.`
          : `The calendar lists "${info.reason}", which may be a day off. Check the district calendar to be sure.`);
    return mk(t, intent, inSession(info) ? 'in_session' : 'check', src, inSession(info) ? 0.8 : 0.4);
  };

  // Days kept back in case a snow day has to be made up.
  const MAKE_UP_RE = /\bmake[- ]?up\b/i;

  /** For a day outside the calendar the app has. */
  AnswerEngine.prototype.unknownDay = function (info, date, intent, src) {
    return mk(`I don't have a calendar entry for ${dateLong(date)} (${info.reason}). Check the district calendar to be sure.`,
              intent, 'unknown', src, 0.4);
  };

  /**
   * "Is school closed tomorrow?" is the same question the other way up, and
   * "Yes - schools are open" is read as a yes by somebody in a hurry.
   */
  function asksIfClosed(n) {
    if (/\boff\b(?!\s*(?:campus|limits|the|my|his|her|their)\b)/.test(n) && !/\b(?:drop\w*|pay|show|turn\w*|cut|call|sign|take|kick) off\b|\bopen\b|\b(?:there|have|be) (?:any )?school\b/.test(n)) return true;
    return /\b(closed|closing|close|cancel\w*|closings?|closures?|called off|out (today|tomorrow|this|next|on|for|mon|tue|wed|thu|fri)|(school|schools|classes|kids|students) (be )?out|snow day|day off|(mon|tues|wednes|thurs|fri)day off|school off|have off|off (today|tomorrow|from|on|for)|a holiday|no school)\b/.test(n) &&
           (/\bno school\b/.test(n) || !/\bopen\b|\b(there|have|be) school\b/.test(n));
  }

  /** Whether anything has been announced, or is listed, about the day, or days, asked about. */
  AnswerEngine.prototype.announced = function (ctx) {
    const slot = ctx.date || { start: ctx.today, end: ctx.today };
    if ((this.pack.calendar || []).some((e) => e.kind !== 'event' && e.date <= isoOf(slot.end) && (e.endDate || e.date) >= isoOf(slot.start) &&
        (e.scope === 'district' || (ctx.school && (e.schoolIds || []).indexOf(ctx.school.id) >= 0)))) return true;
    return (this.pack.alerts || []).some((a) => {
      const d = a.date >= isoOf(slot.start) && a.date <= isoOf(slot.end) && fromISO(a.date);
      return !!d && !!this.alertOn(d, ctx.school);
    });
  };

  /** What has been announced for tomorrow, for a question that named no day. */
  AnswerEngine.prototype.tomorrowToo = function (ctx) {
    if (ctx.date) return this.weekAfter(ctx);
    const next = addDays(ctx.today, 1), then = this.dayInfo(next, ctx.school);
    return then.alert && then.kind !== 'regular' ? `\n${dateLong(next)} is different. ${terminated(then.reason)}` : '';
  };

  /** "Next Wednesday", said on a Tuesday, may be tomorrow or the one after. */
  AnswerEngine.prototype.weekAfter = function (ctx) {
    if (!ctx.date || ctx.date.isRange || !/^next \w+day$/.test(ctx.date.phrase || '') || dayDiff(ctx.today, ctx.date.start) > 6) return '';
    const d = addDays(ctx.date.start, 7), first = this.dayInfo(ctx.date.start, ctx.school), head = `\nIf you mean ${dateLong(d)}: `;
    let info = this.dayInfo(d, ctx.school);
    if (info.kind === 'regular' && !ctx.school) {
      const some = this.someSchools(d, ctx);
      if (some.info) info = some.info; else if (some.lines) return head + some.lines;
    }
    const why = info.reason ? ` (${info.reason})` : '';
    return info.kind === 'closed' ? `${head}schools are closed${why}.` : inSession(info) ? head + info.entry.say : info.kind === 'check' ? `${head}check with the district. ${terminated(info.reason)}`
      : info.kind !== 'regular' && OPEN_KINDS.indexOf(info.kind) >= 0 ? `${head}${info.kind.replace(/_/g, ' ')}${why}.` : info.kind === 'regular' && first.kind !== 'regular' ? `${head}a normal full day.` : '';
  };

  AnswerEngine.prototype.rSchoolStatus = function (ctx) {
    // Without a published schedule, every weekday looks like a normal school
    // day, so this would answer "yes, open" on Thanksgiving.
    if (!this.publishesSchoolSchedule && !this.announced(ctx)) return this.noScheduleAnswer('school_status');
    const year = namedYear(ctx.norm, ctx.today);
    if (!ctx.date && (this.asksAboutSomeOtherDay(ctx.norm) || (year && year !== ctx.today.getUTCFullYear()))) {
      return mk('I\'m not sure which day you mean. Try naming the date — ' +
                '"is there school on December 24" — or ask about today or tomorrow.',
                'school_status', 'unclear_date', [this.urls.calendar], 0.2);
    }
    const slot = ctx.date || { start: ctx.today, end: ctx.today, isRange: false, phrase: 'today' };
    const label = ctx.school ? ctx.school.name : this.allSchoolsLabel;
    const isAre = ctx.school ? 'is' : 'are';

    if (slot.isRange) {
      const lines = [];
      for (let d = slot.start; isoOf(d) <= isoOf(slot.end); d = addDays(d, 1)) {
        let info = this.dayInfo(d, ctx.school);
        if (info.kind === 'weekend') continue;
        const some = info.kind === 'regular' ? this.someSchools(d, ctx) : {};
        if (some.info) info = some.info;
        const desc = info.kind === 'closed' ? `closed - ${info.reason}`
          : info.kind === 'early_dismissal' ? `early dismissal - ${info.reason}`
          : info.kind === 'delayed_opening' ? `delayed opening - ${info.reason}`
          : inSession(info) ? `there is school, but check the time - ${info.reason}`
          : info.kind === 'check' ? `check the ${info.alert ? 'announcement' : 'calendar'} - ${info.reason}`
          : info.kind === 'regular' ? (some.lines ? `not every school is the same. ${some.lines}` : 'normal full day') : 'no calendar entry';
        lines.push(`${dateShort(d)}: ${desc}`);
      }
      if (!lines.length) {
        return mk(`There is no school ${/weekend/.test(slot.phrase) ? slot.phrase : 'on a weekend'}.`,
                  'school_status', 'weekend', [this.urls.calendar], 0.95);
      }
      return mk(`${label} for ${slot.phrase}:\n${lines.join('\n')}`, 'school_status', 'range',
                [this.urls.events], 0.85, ctx.school ? ctx.school.id : '');
    }

    const date = slot.start;
    let info = this.dayInfo(date, ctx.school);
    const some = info.kind === 'regular' ? this.someSchools(date, ctx) : {};
    if (some.info) info = some.info;
    const src = [];
    if (info.entry) src.push(info.entry.url);
    if (info.alert) src.push(this.urls.feed);
    src.push(this.urls.calendar);

    if (info.kind === 'check') return this.checkAnswer(info, date, label, isAre, 'school_status', src);

    let note = '';
    if (info.alert) {
      const p = info.alert.postedAt ? new Date(info.alert.postedAt) : null;
      note = p && !isNaN(p) ? `\nDistrict announcement posted ${p.toLocaleString('en-US',
        { weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit', timeZone: this.tz })}.`
        : '\nFrom a district announcement.';
    }

    note += this.tomorrowToo(ctx);
    const yes = asksIfClosed(ctx.norm) ? 'No' : 'Yes', no = yes === 'Yes' ? 'No' : 'Yes';
    // "Is tomorrow a full day", of a half day.
    const plan = this.blind ? 'scheduled to be ' : '';
    const short = /\b(?:full|normal|regular)\s+(?:(?:school|class)\s+)?(?:day|schedule|hours)\b/.test(ctx.norm) ? 'No' : yes;
    switch (info.kind) {
      case 'weekend':
        return mk(`${dateLong(date)} is a ${weekdayName(date)}, so there is no school.` + note,
                  'school_status', 'weekend', src, 0.95);
      case 'closed': {
        let t = `${no} - ${label} ${isAre} closed on ${dateLong(date)}.`;
        if (info.reason) t += ' Reason: ' + terminated(info.reason);
        if (info.entry && MAKE_UP_RE.test(info.reason)) {
          t += ' The district may hold school that day to make up for an emergency closing, so check closer to it.';
        }
        return mk(t + note, 'school_status', 'closed', src, 0.95);
      }
      case 'early_dismissal': {
        let t = `${short} - ${label} ${isAre} ${plan}open on ${dateLong(date)}, but it is an early dismissal day (${info.reason}).`;
        const bl = this.bellLines(ctx, 'early_dismissal', info);
        if (bl) t += '\n' + bl;
        return mk(t + note, 'school_status', 'early_dismissal', src, 0.9);
      }
      case 'delayed_opening': {
        let t = `${short} - ${label} ${isAre} ${plan}open on ${dateLong(date)}, on a delayed opening (${info.reason}).`;
        const bl = this.bellLines(ctx, 'delayed_opening', info);
        if (bl) t += '\n' + bl;
        return mk(t + note, 'school_status', 'delayed_opening', src, 0.9);
      }
      case 'regular':
        return mk(`${yes} - ${label} ${isAre} ${plan}open on ${dateLong(date)}, a normal full day.` + (some.note || '') + note,
                  'school_status', 'open', src, 0.85);
      default:
        return this.unknownDay(info, date, 'school_status', src);
    }
  };

  AnswerEngine.prototype.rDaySchedule = function (ctx) {
    if (!this.publishesSchoolSchedule && !this.announced(ctx)) return this.noScheduleAnswer('day_schedule');
    const asked = ctx.scheduleKind;
    const slot = ctx.date || { start: ctx.today, end: ctx.today, isRange: false, phrase: 'today' };

    if (slot.isRange) {
      const hits = [];
      for (let d = slot.start; isoOf(d) <= isoOf(slot.end); d = addDays(d, 1)) {
        let info = this.dayInfo(d, ctx.school);
        const some = info.kind === 'regular' ? this.someSchools(d, ctx) : {};
        if (some.info) info = some.info;
        const what = (asked === 'single_session' ? 'early_dismissal' : asked || '').replace(/_/g, ' ');
        if (some.lines && (!asked || some.lines.toLowerCase().indexOf(what) >= 0)) hits.push(`${dateShort(d)} - some schools only. ${some.lines}`);
        else if (asked && info.kind === asked) hits.push(`${dateShort(d)} - ${info.reason}`);
        else if ((!asked && ['early_dismissal', 'delayed_opening', 'closed'].indexOf(info.kind) >= 0) ||
                 info.kind === 'check') {
          hits.push(`${dateShort(d)} - ${inSession(info) ? 'there is school, but check the time' : info.kind === 'check' ? 'check the calendar' : info.kind}: ${info.reason}`);
        }
      }
      if (!hits.length) {
        const what = asked ? asked.replace(/_/g, ' ') : 'schedule change';
        return mk(`No ${what} is listed for ${slot.phrase}.`, 'day_schedule', 'none', [this.urls.events], 0.85);
      }
      return mk(`For ${slot.phrase}:\n${hits.join('\n')}`, 'day_schedule', 'range', [this.urls.events], 0.9);
    }

    const date = slot.start;
    let info = this.dayInfo(date, ctx.school);
    const some = info.kind === 'regular' ? this.someSchools(date, ctx) : {};
    if (some.info) info = some.info;
    const src = [];
    if (info.entry) src.push(info.entry.url);
    src.push(this.urls.hours);

    if (info.kind === 'unknown') return this.unknownDay(info, date, 'day_schedule', [this.urls.calendar]);

    if (info.kind === 'weekend') {
      return mk(`${dateLong(date)} is a ${weekdayName(date)} - no school.`, 'day_schedule', 'weekend', src, 0.95);
    }
    if (info.kind === 'closed') {
      const why = info.reason ? ` (${info.reason})` : '';
      return mk(`Schools are closed on ${dateLong(date)}${why}, so there is no dismissal.`,
                'day_schedule', 'closed', src, 0.92);
    }
    if (info.kind === 'check') {
      return this.checkAnswer(info, date, ctx.school ? ctx.school.name : this.allSchoolsLabel,
                              ctx.school ? 'is' : 'are', 'day_schedule', src);
    }

    // The district runs "Single Session Day" and "Early Dismissal" on the same
    // shortened schedule, and dayInfo folds both into early_dismissal.
    let effective = asked || 'early_dismissal';
    if (effective === 'single_session') effective = 'early_dismissal';
    const what = effective.replace(/_/g, ' ');
    const article = 'aeiou'.indexOf(what[0]) >= 0 ? 'an' : 'a';

    if (info.kind === effective || info.also === effective) {
      let t = `Yes - ${dateLong(date)} is ${article} ${what} (${info.reason}).`;
      const bl = this.bellLines(ctx, effective, info);
      if (bl) t += '\n' + bl;
      return mk(t + this.tomorrowToo(ctx), 'day_schedule', effective, src, 0.92);
    }

    let t = `No - ${dateLong(date)} is not ${article} ${what}.`;
    if (some.note) {
      t = some.lines.toLowerCase().indexOf(what) < 0 ? t + some.note
        : `${dateLong(date)} is ${article} ${what} at some schools only. ${some.lines}`;
    } else if (info.kind === 'regular') {
      t += ' It is a normal full day.';
      const bl = this.bellLines(ctx, 'regular');
      if (bl) t += '\n' + bl;
    } else if (info.kind === 'early_dismissal' || info.kind === 'delayed_opening') {
      t += ` It is listed as ${info.kind.replace(/_/g, ' ')} (${info.reason}).`;
    }
    return mk(t + this.tomorrowToo(ctx), 'day_schedule', 'no', src, 0.88);
  };

  AnswerEngine.prototype.rBellTimes = function (ctx) {
    let date = (ctx.date && !ctx.date.isRange) ? ctx.date.start : null, soon = '', usual = false;
    // "What time does school end on the last day"
    const end = /\b(first|last) day\b(?! of (?:the )?(?:week|month))/.exec(ctx.norm);
    // "What time does school start", on the morning of a delay.
    if (!ctx.date && !end && (!ctx.scheduleKind || ctx.scheduleKind === 'closed')) {
      const changed = (d) => { const i = this.dayInfo(d, ctx.school); return (i.alert || i.entry) && i.kind !== 'regular' ? i : null; };
      const next = addDays(ctx.today, 1), now = changed(ctx.today), then = changed(next);
      if (now && (now.alert || OPEN_KINDS.indexOf(now.kind) >= 0)) { date = ctx.today; usual = !now.alert; }
      else if (now) soon = `\nToday, ${dateLong(ctx.today)}, is not a regular day. ${terminated(now.reason)}`;
      else if (then) soon = `\n${dateLong(next)} is different. ${terminated(then.reason)}`;
    }
    let dayKind = 'regular', reason = '', note = '', day = null;

    if (!date && !ctx.date && end) {
      const e = (this.pack.calendar || []).filter((x) => yearEdge(x) === end[1] && this.speaksFor(x, ctx.school) &&
        (end[1] === 'first' || (x.endDate || x.date) >= isoOf(ctx.today)))
        .sort((a, b) => a.date.localeCompare(b.date)).pop();
      if (e) { date = fromISO(end[1] === 'last' && !/\bsummer\b/i.test(e.title) ? e.endDate || e.date : e.date); soon = ''; }
    }
    if (!date && ctx.scheduleKind) {
      if (ctx.scheduleKind === 'delayed_opening') { dayKind = 'delayed_opening'; day = { kind: dayKind, reason: ctx.norm }; }
      else if (ctx.scheduleKind === 'early_dismissal' || ctx.scheduleKind === 'single_session') dayKind = 'early_dismissal';
    }

    if (date) {
      let info = this.dayInfo(date, ctx.school);
      if (info.kind === 'regular') {
        const some = this.someSchools(date, ctx);
        if (some.info) info = some.info;
        note = some.note || '';
      }
      if (info.kind === 'unknown') return this.unknownDay(info, date, 'bell_times', [this.urls.calendar]);
      if (info.kind === 'weekend') {
        return mk(`${dateLong(date)} is a ${weekdayName(date)} - no school.`, 'bell_times', 'weekend', [this.urls.hours], 0.95);
      }
      if (info.kind === 'closed') {
        const why = info.reason ? ` (${info.reason})` : '';
        return mk(`Schools are closed on ${dateLong(date)}${why}.`, 'bell_times', 'closed', [this.urls.calendar], 0.92);
      }
      if (info.kind === 'check') {
        return this.checkAnswer(info, date, ctx.school ? ctx.school.name : this.allSchoolsLabel,
                                ctx.school ? 'is' : 'are', 'bell_times', [this.urls.calendar]);
      }
      if (info.kind === 'early_dismissal' || info.kind === 'delayed_opening') {
        dayKind = info.kind; reason = info.reason; day = info;
      }
    }

    const bl = this.bellLines(ctx, dayKind, day);
    if (this.schoolBells && ctx.school && !this.bellFor(ctx.school)) return this.hoursNotPublished(ctx, date, dayKind, day);
    if (!bl) return mk("I don't have published hours for that.", 'bell_times', 'none', [], 0.3);

    let head;
    if (date) {
      head = dayKind === 'regular' ? `Hours for ${dateLong(date)}:`
        : `${dateLong(date)} is ${dayKind.replace(/_/g, ' ')} (${reason}). Hours:`;
    } else if (dayKind === 'delayed_opening') head = 'Delayed opening hours:';
    else if (dayKind === 'early_dismissal') head = 'Early dismissal / single session hours:';
    else head = 'Regular school hours:';

    // "What time is dismissal Thursday and Friday", "this week": the days that
    // are not like the others.
    const few = ctx.date && ctx.date.isRange && dayDiff(ctx.date.start, ctx.date.end) <= 7 && dayKind === 'regular';
    if (few) {
      const odd = [];
      for (let d = ctx.date.start; d <= ctx.date.end; d = addDays(d, 1)) {
        let info = this.dayInfo(d, ctx.school);
        if (info.kind === 'regular' && !ctx.school) {
          const some = this.someSchools(d, ctx);
          if (some.info) info = some.info;
          else if (some.lines) odd.push(`${dateLong(d)}: ${some.lines}`);
        }
        if (info.kind === 'unknown') return this.unknownDay(info, d, 'bell_times', [this.urls.calendar]);
        if (info.kind === 'weekend' || info.kind === 'regular') continue;
        const why = info.reason ? ` (${info.reason})` : '';
        odd.push(info.kind === 'closed' ? `${dateLong(d)}: schools are closed${why}.`
          : inSession(info) ? `${dateLong(d)}: ${info.entry.say}`
          : info.kind === 'check' ? `${dateLong(d)}: check with the district. ${terminated(info.reason)}`
          : `${dateLong(d)} is ${info.kind.replace(/_/g, ' ')}${why}:\n${this.bellLines(ctx, info.kind, info)}`);
      }
      if (odd.length) note += `\nNot every day is a regular day:\n${odd.join('\n')}`;
    }

    let t = `${head}\n${bl}${note}${soon}`;
    t += this.weekAfter(ctx);
    if (usual) t += `\nOn a regular day:\n${this.bellLines(ctx, 'regular', null)}`;
    if (dayKind === 'regular' && !date && !few && this.schoolBells) {
      const b = this.bellFor(ctx.school);
      if (b && b.early && b.delayed) t += `\nOn an early dismissal day it ends at ${time12(b.early.end)}. On a delayed opening it starts at ${time12(b.delayed.start)}.`;
    } else if (dayKind === 'regular' && !date && !few) {
      t += '\nDelayed opening starts 2 hours later; early dismissal/single session ends early.';
    }
    return mk(t, 'bell_times', dayKind, [this.urls.hours], 0.9, ctx.school ? ctx.school.id : '');
  };

  /**
   * A school that has not posted its hours, in a district whose calendar
   * gives the time that every school lets out on a half day.
   */
  AnswerEngine.prototype.hoursNotPublished = function (ctx, date, dayKind, day) {
    const c = (this.pack.contacts || []).find((x) => x.schoolId === ctx.school.id) || {}, name = ctx.school.name;
    const office = c.phone ? ` Its office is ${c.phone}.` : '';
    const half = (this.pack.calendar || []).filter((e) => e.kind === 'early_dismissal' && this.speaksFor(e, ctx.school));
    const ends = half.map((e) => e.endTime).filter((t, i, l) => t && l.indexOf(t) === i), usual = ends.length === 1 ? time12(ends[0]) : '';
    const rest = `The school hasn't published its regular hours.${office}`;
    const src = [this.urls.calendar, ctx.school.url];
    if (dayKind === 'early_dismissal' && date) {
      const end = day && day.entry && day.entry.endTime;
      if (end) return mk(`${name} lets out at ${time12(end)} on ${dateLong(date)}, an early dismissal day. That is the time on the district calendar.\n${rest}`, 'bell_times', dayKind, src, 0.9, ctx.school.id);
      return mk(`${dateLong(date)} is an early dismissal day at ${name}, but the district calendar gives no time for it.${usual ? ` Its other early dismissals are at ${usual}, so check with the school.` : ''}\n${rest}`, 'bell_times', dayKind, src, 0.6, ctx.school.id);
    }
    if (dayKind === 'early_dismissal' && usual) return mk(`${name} lets out at ${usual} on early dismissal days, the time on the district calendar.\n${rest}`, 'bell_times', dayKind, src, 0.85, ctx.school.id);
    return mk(`${name} hasn't published its regular hours where Schoolo could find them.${office}` +
              (usual ? `\nOn early dismissal days it lets out at ${usual}, the time on the district calendar.` : ''), 'bell_times', 'none', src, 0.5, ctx.school.id);
  };

  /** "When is the next school day", "the next long weekend". */
  AnswerEngine.prototype.nextOpenOrOff = function (ctx, weekend) {
    if (!this.publishesSchoolSchedule) return this.noScheduleAnswer('next_occurrence');
    const src = [this.urls.calendar], unsure = [];
    for (let i = 1; i < 200; i++) {
      const d = addDays(ctx.today, i), info = this.dayInfo(d, ctx.school), wd = weekday(d);
      if (info.kind === 'weekend') continue;
      if (weekend) {
        if (info.kind !== 'closed' || (wd !== 1 && wd !== 5)) continue;
        const off = (x) => ['weekend', 'closed'].indexOf(this.dayInfo(x, ctx.school).kind) >= 0;
        let a = d, z = d;
        while (off(addDays(a, -1)) && dayDiff(a, d) < 14) a = addDays(a, -1);
        while (off(addDays(z, 1)) && dayDiff(d, z) < 14) z = addDays(z, 1);
        return mk(`The next one is ${dateRange(a, z)}. ${terminated(info.reason)}`, 'next_occurrence', 'closed', src, 0.85);
      }
      if (info.kind === 'closed') continue;
      if (inSession(info)) return mk(unsure.concat(`The next ${unsure.length ? 'day I can be sure of' : 'school day'} is ${dateLong(d)}.`, info.entry.say).join('\n'), 'next_occurrence', 'open', src, 0.8);
      if (info.kind === 'check' || info.kind === 'unknown') {
        if (info.kind === 'unknown' && unsure.length) continue;
        unsure.push(info.kind === 'check' ? `I can't tell about ${dateLong(d)}: ${terminated(info.reason)}` : `I don't have a calendar entry for ${dateLong(d)} (${info.reason}).`);
        if (info.kind === 'unknown' && i > 14) break;
        continue;
      }
      const how = info.kind === 'early_dismissal' ? `, an early dismissal day (${info.reason})` : info.kind === 'delayed_opening' ? `, on a delayed opening (${info.reason})` : '';
      return mk(unsure.concat(`The next ${unsure.length ? 'day I can be sure of' : 'school day'} is ${dateLong(d)}${how}.`).join('\n'), 'next_occurrence', 'open', src, 0.85);
    }
    return mk(unsure.concat('Check the district calendar to be sure.').join('\n'), 'next_occurrence', 'none', src, 0.4);
  };

  AnswerEngine.prototype.rNextOccurrence = function (ctx) {
    if (/\bnext (school day|day of (school|classes))\b|\bwhen is school next\b/.test(ctx.norm)) return this.nextOpenOrOff(ctx, false);
    if (/\blong weekend\b/.test(ctx.norm)) return this.nextOpenOrOff(ctx, true);
    const k = ctx.scheduleKind;
    const wanted = k === 'early_dismissal' ? ['early_dismissal', 'single_session']
      : k === 'single_session' ? ['single_session']
      : k === 'delayed_opening' ? ['delayed_opening']
      : k === 'closed' ? ['closed', 'break', 'no_school_students']
      : ['closed', 'break', 'no_school_students', 'early_dismissal', 'single_session', 'delayed_opening'];

    const sid = ctx.school ? ctx.school.id : null;
    const todayKey = isoOf(ctx.today);
    let best = null;
    for (const e of (this.pack.calendar || [])) {
      if (wanted.indexOf(e.kind) < 0) continue;
      if (e.scope !== 'district') {
        if (!sid || (e.schoolIds || []).indexOf(sid) < 0) continue;
      }
      if (e.date < todayKey) continue;
      if (best && e.date >= best.date) continue;
      // Closed for snow, or called off, since the calendar was printed.
      if (e.scope === 'district' && (e.endDate || e.date) === e.date) {
        const now = this.dayInfo(fromISO(e.date), ctx.school);
        if (now.alert && now.kind !== 'check' && wanted.indexOf(now.kind) < 0) continue;
      }
      best = e;
    }

    // Announced, and so not on the calendar.
    const kinds = k === 'closed' ? ['closed'] : k === 'delayed_opening' ? ['delayed_opening']
      : k === 'early_dismissal' || k === 'single_session' ? ['early_dismissal'] : ['closed', 'delayed_opening', 'early_dismissal'];
    for (let i = 0; i < 60; i++) {
      const d = addDays(ctx.today, i);
      if (best && best.date <= isoOf(d)) break;
      const info = this.dayInfo(d, ctx.school);
      if (!info.alert || kinds.indexOf(info.kind) < 0) continue;
      let t = `The next one is ${dateLong(d)} (${i === 0 ? 'today' : i === 1 ? 'tomorrow' : `in ${i} days`}), from an announcement: ${terminated(info.reason)}`;
      const bl = info.kind === 'closed' ? '' : this.bellLines(ctx, info.kind, info);
      if (bl) t += '\n' + bl;
      return mk(t, 'next_occurrence', info.kind, [this.urls.feed], 0.9);
    }
    // At some schools, when none is chosen, and sooner than the district's.
    const early = !sid && (this.pack.calendar || []).filter((e) => wanted.indexOf(e.kind) >= 0 && e.scope !== 'district' && e.date >= todayKey &&
      !(this.pack.calendar || []).some((x) => x.scope === 'district' && OFF_KINDS.indexOf(x.kind) >= 0 && x.date <= e.date && (x.endDate || x.date) >= e.date) &&
      (!best || e.date < best.date)).map((e) => ({ e: e, who: (this.pack.schools || []).filter((s) => (e.schoolIds || []).indexOf(s.id) >= 0 && (!ctx.level || s.level === ctx.level)) }))
      .filter((x) => x.who.length).sort((a, b) => a.e.date.localeCompare(b.e.date))[0];
    let sooner = '';
    if (early) {
      const day = early.e.date, on = (this.pack.schools || []).filter((s) => (!ctx.level || s.level === ctx.level) &&
        (this.pack.calendar || []).some((e) => e.date === day && wanted.indexOf(e.kind) >= 0 && (e.schoolIds || []).indexOf(s.id) >= 0));
      sooner = `${best ? '\nSooner, at some schools only' : 'The next one is at some schools only'}: ${dateRange(fromISO(day), fromISO(early.e.endDate) || fromISO(day))} - ${early.e.title} (${listNames(on.map((s) => s.shortName || s.name))}).`;
    }
    // "Veterans Day", with no word on whether school is closed for it.
    let maybeOff = '';
    if (!k || k === 'closed') {
      const e = (this.pack.calendar || []).filter((x) => x.kind === 'check' && x.date >= todayKey && (x.scope === 'district' || (sid && (x.schoolIds || []).indexOf(sid) >= 0)) &&
        (!best || x.date < best.date) && !x.say && this.dayInfo(fromISO(x.date), ctx.school).kind === 'check').sort((a, b) => a.date.localeCompare(b.date))[0];
      if (e) maybeOff = `\nBefore that, the calendar lists "${e.title}" on ${dateLong(fromISO(e.date))} without saying whether school is closed, so check with the district.`;
    }
    if (!best && !sooner && maybeOff) {
      return mk(maybeOff.replace('\nBefore that, the', 'The'), 'next_occurrence', 'check', [this.urls.calendar], 0.6);
    }
    if (!best && sooner) return mk(sooner, 'next_occurrence', early.e.kind, [early.e.url], 0.8);

    if (!best) {
      const what = k ? k.replace(/_/g, ' ') : 'schedule change';
      return mk(`Nothing further is published for a ${what} this school year.`,
                'next_occurrence', 'none', [this.urls.events], 0.6);
    }

    const s = fromISO(best.date), e2 = fromISO(best.endDate) || s;
    const days = dayDiff(ctx.today, s);
    const when = days === 0 ? 'today' : days === 1 ? 'tomorrow' : `in ${days} days`;
    const change = this.dayInfo(s, ctx.school);
    if (change.kind === 'check' && change.alert) {
      return mk(`The calendar lists ${best.title} on ${dateLong(s)} (${when}), but an announcement may change that: "${change.reason}" Check with the district to be sure.` + sooner,
                'next_occurrence', 'check', [this.urls.feed, best.url], 0.6);
    }
    let t = `The next one is ${dateRange(s, e2)} - ${best.title} (${when}).` + maybeOff;
    if (['early_dismissal', 'single_session', 'delayed_opening'].indexOf(best.kind) >= 0) {
      const bl = this.bellLines(Object.assign({}, ctx, { date: null }), best.kind === 'delayed_opening' ? 'delayed_opening' : 'early_dismissal', this.schoolBells ? { kind: best.kind === 'delayed_opening' ? 'delayed_opening' : 'early_dismissal', reason: '', entry: best } : undefined);
      if (bl) t += '\n' + bl;
    }
    return mk(t + sooner, 'next_occurrence', best.kind, [best.url], 0.9);
  };

  AnswerEngine.prototype.rBreakDates = function (ctx) {
    const before = this.lastBefore(ctx);
    if (before) return before;
    let brk = ctx.break_;
    if (!brk) {
      if (matches(ctx.norm, 'last day')) brk = 'summer break';
      else if (matches(ctx.norm, 'first day|when (does|do|will) (school|classes) (start|begin|open)')) brk = '__first__';
    }

    let cands;
    if (brk === '__first__') {
      cands = (this.pack.calendar || []).filter((e) => e.kind === 'first_day');
    } else {
      const syn = (brk && this.rules.breaks && this.rules.breaks[brk]) || ['recess', 'break'];
      cands = (this.pack.calendar || []).filter((e) => {
        const t = (e.title || '').toLowerCase();
        return syn.some((s) => t.indexOf(String(s).toLowerCase()) >= 0);
      });
    }

    if (!cands.length) {
      if (!this.publishesSchoolSchedule) return this.noScheduleAnswer('break_dates');
      const month = (this.rules.breakMonths || {})[brk];
      if (month) return this.daysOffIn(month, brk, ctx);
      return mk(`I couldn't find ${brk || 'that break'} on the published calendar.`,
                'break_dates', 'none', [this.urls.calendar], 0.4);
    }

    // A break closes the whole district, so the district's own entry is the
    // answer. Without this, a school's "FDR Thanksgiving Feast" or "Single
    // Session Day- Spring Break" outranks the actual recess and a parent is
    // told the wrong week.
    const all = brk === 'summer break' ? (this.pack.calendar || []).filter((e) => e.kind === 'last_day' && yearEdge(e) === 'last' && (e.scope === 'district' || (ctx.school && (e.schoolIds || []).indexOf(ctx.school.id) >= 0))) : [];
    const districtOnly = cands.filter((e) => e.scope === 'district');
    const own = cands.filter((e) => ctx.school && (e.schoolIds || []).indexOf(ctx.school.id) >= 0);
    if (districtOnly.length) cands = districtOnly;
    else if (own.length) cands = own;

    // "Spring break 2028", with this year's calendar in hand.
    const year = namedYear(ctx.norm, ctx.today), sy = year ? 0 : namedSchoolYear(ctx.norm, ctx.today);
    if (year || sy) {
      const that = cands.filter((e) => (year ? +e.date.slice(0, 4) === year : e.date >= `${sy}-07-01` && e.date < `${sy + 1}-07-01`));
      if (!that.length) {
        const e = cands.slice().sort((a, b) => b.date.localeCompare(a.date))[0];
        return mk(`The calendar I have doesn't show that for ${year || `${sy}-${sy + 1}`}. What it has is ${e.title}: ` +
                  `${dateRange(fromISO(e.date), fromISO(e.endDate) || fromISO(e.date))}.`,
                  'break_dates', 'none', [e.url, this.urls.calendar], 0.5);
      }
      cands = that;
    }

    // Another school's dates are worth having, and are not this school's.
    const elsewhere = (e) => {
      if (e.scope === 'district' || (ctx.school && (e.schoolIds || []).indexOf(ctx.school.id) >= 0)) return '';
      const names = (this.pack.schools || []).filter((s) => (e.schoolIds || []).indexOf(s.id) >= 0).map((s) => s.shortName || s.name);
      return names.length ? ` That is on the calendar of ${listNames(names)}, so check with ${ctx.school ? ctx.school.name : 'your school'}.` : '';
    };
    const todayKey = isoOf(ctx.today);
    const future = cands.filter((e) => (e.endDate || e.date) >= todayKey).sort((a, b) => a.date.localeCompare(b.date));
    const past = cands.slice().sort((a, b) => b.date.localeCompare(a.date));
    let pick = future[0] || past[0];
    const what = String(brk || 'break').replace(/^(thanksgiving|christmas|february)/, (w) => w.charAt(0).toUpperCase() + w.slice(1)), called = (e) => e.title.replace(/[,\s-]+schools?(?: and offices)? closed\W*$/i, ''), range = (e) => dateRange(fromISO(e.date), fromISO(e.endDate) || fromISO(e.date));
    if (wantsNext(ctx.norm) && future[0] && future[0].date <= todayKey && pick.kind !== 'last_day') {
      // On now, and they asked for the next one.
      const later = future.find((e) => dayDiff(fromISO(future[0].endDate || future[0].date), fromISO(e.date)) > 30);
      const now = `${called(pick)} is on now: ${range(pick)}.`;
      if (!later) return mk(`${now}${this.returnLine(addDays(fromISO(pick.endDate || pick.date), 1), ctx.school)} The next ${what} after that isn't on the calendar yet.`, 'break_dates', 'break', [pick.url, this.urls.calendar], 0.9);
      pick = later;
    }
    // "Early Dismissal - Last Week of School" names the last day, and runs for
    // five. The day the calendar itself calls the last one is the answer.
    if (all.length && pick.kind !== 'last_day' && !/\bsummer\b/i.test(pick.title) && !FEW_FIRST.test(ctx.norm)) {
      const until = pick.date.slice(5) < '07' ? pick.date.slice(0, 4) + '-07-31' : pick.date;
      const real = all.filter((e) => e.date >= pick.date && e.date <= until).sort((a, b) => a.date.localeCompare(b.date))[0];
      if (real) pick = real;
    }

    if ((pick.endDate || pick.date) < todayKey && !year && !sy && !LOOKS_BACK.test(ctx.norm)) {
      if (brk === '__first__' || pick.kind === 'last_day') {
        return mk(`The next school year's ${pick.kind === 'last_day' ? 'last' : 'first'} day isn't on the calendar yet. This year's was ${range(pick)}.`,
                  'break_dates', 'none', [pick.url, this.urls.calendar], 0.8);
      }
      return mk(`The next ${what} isn't on the calendar yet. The last one was ${called(pick)}, ${range(pick)}.${elsewhere(pick)}`,
                'break_dates', 'none', [pick.url, this.urls.calendar], 0.8);
    }

    const s = fromISO(pick.date), e2 = fromISO(pick.endDate) || s;
    if (!s) return mk("I couldn't read that calendar entry.", 'break_dates', 'none', [], 0.2);
    const nDays = dayDiff(s, e2) + 1;

    let t = `${pick.title}: ${dateRange(s, e2)}`;
    if (nDays > 1) t += ` (${nDays} days)`;
    t += '.';
    t += elsewhere(pick);

    if ((pick.endDate || pick.date) >= todayKey) {
      const away = dayDiff(ctx.today, s);
      const verb = nDays > 1 ? 'starts' : 'is';
      t += away < 0 ? ' It is on now.' : away === 0 ? ` That ${verb} today.`
        : away === 1 ? ` That ${verb} tomorrow.` : ` That ${verb} in ${away} days.`;
      // Nobody returns the day after the last day of school.
      if (pick.kind !== 'last_day' && pick.kind !== 'first_day') t += this.returnLine(addDays(e2, 1), ctx.school);
    } else if (pick.kind === 'first_day') {
      t += " The next school year's first day isn't on the calendar yet.";
    }
    return mk(t, 'break_dates', 'break', [pick.url, this.urls.calendar], 0.92);
  };

  /** "When is the last day of school before winter break?" Null when the calendar has no such break. */
  AnswerEngine.prototype.lastBefore = function (ctx) {
    const m = /\blast (?:school |full )?day\b.*?\b(?:before|until) (?:the )?(.+)$/.exec(ctx.norm);
    const edge = m && (this.breakEdge(m[1], 'before', ctx.today, ctx.school) || this.resolveDate(m[1], ctx.today, ctx.school));
    if (!edge || edge.isRange) return null;
    for (let d = addDays(edge.start, -1), i = 0; i < 12; d = addDays(d, -1), i++) {
      const info = this.dayInfo(d, ctx.school);
      if (info.kind === 'weekend' || info.kind === 'closed') continue;
      if (inSession(info)) return mk(`The last school day before that is ${dateLong(d)}.\n${info.entry.say}`, 'break_dates', 'last_before', [this.urls.calendar], 0.8);
      if (OPEN_KINDS.indexOf(info.kind) < 0) return this.checkAnswer(info, d, ctx.school ? ctx.school.name : this.allSchoolsLabel, ctx.school ? 'is' : 'are', 'break_dates', [this.urls.calendar]);
      const what = info.kind === 'regular' ? 'a normal full day' : `${info.kind === 'early_dismissal' ? 'an early dismissal' : 'a delayed opening'} day (${info.reason})`;
      const bl = info.kind === 'regular' ? '' : this.bellLines(ctx, info.kind, info);
      return mk(`The last school day before that is ${dateLong(d)}, ${what}.${bl ? '\n' + bl : ''}`, 'break_dates', 'last_before', [this.urls.calendar], 0.9);
    }
    return null;
  };

  /** " Students return Tue, Mar 30." and any day off still in the way. */
  AnswerEngine.prototype.returnLine = function (from, school) {
    const back = this.nextOpenDay(from, school);
    if (!back) return '';
    const say = (l) => l.map((x) => `${dateShort(x.date)} (${x.info.reason.replace(/[.!]+$/, '')})`).join(', ');
    const extra = back.off.filter((x) => x.info.kind !== 'check'), unsure = back.off.filter((x) => x.info.kind === 'check');
    return (extra.length ? ` Schools are also closed ${say(extra)}.` : '') +
           (unsure.length ? ` I can't tell about ${say(unsure)}, so check with the district.` : '') +
           ` Students return ${dateShort(back.date)}${unsure.length ? ' at the latest' : ''}.`;
  };

  /** No such break on the calendar: the days off that month instead. */
  AnswerEngine.prototype.daysOffIn = function (month, name, ctx) {
    const monthName = fmtDate(anchor(2026, month, 1), { month: 'long' });
    const slot = this.resolveDate(monthName.toLowerCase(), ctx.today);
    const lines = [];
    for (let d = slot.start; isoOf(d) <= isoOf(slot.end); d = addDays(d, 1)) {
      const info = this.dayInfo(d, ctx.school);
      if (info.kind === 'closed') lines.push(`${dateShort(d)} - ${info.reason}`);
    }
    const t = `There is no ${titleCase(name)} on the published calendar. ` + (lines.length
      ? `Days off in ${monthName}:\n${lines.join('\n')}`
      : `It lists no days off in ${monthName}.`);
    return mk(t, 'break_dates', 'none', [this.urls.calendar], 0.7);
  };

  /** "When do we go back to school?" */
  AnswerEngine.prototype.rBackToSchool = function (ctx) {
    if (!this.publishesSchoolSchedule) return this.noScheduleAnswer('back_to_school');
    const src = [this.urls.calendar];
    const from = ctx.date && !ctx.date.isRange ? ctx.date.start : ctx.today;
    const info = this.dayInfo(from, ctx.school);
    const back = this.nextOpenDay(from, ctx.school);

    if (back && isoOf(back.date) === isoOf(from)) {
      // The evening before a day off: they mean after that one.
      for (let i = 1; !ctx.date && i < 5; i++) {
        const d = addDays(from, i), off = this.dayInfo(d, ctx.school);
        if (off.kind === 'closed') {
          const a = this.rBackToSchool(Object.assign({}, ctx, { date: { start: d, end: d, isRange: false, phrase: '' } }));
          a.answer = `There is ${this.dayInfo(from, ctx.school).kind === 'check' && !inSession(this.dayInfo(from, ctx.school)) ? 'an announcement about' : 'school'} today, and no school on ${dateLong(d)}. ${a.answer}`;
          return a;
        }
      }
      // Already in school: they mean after the next break.
      const days = isoOf(from) === isoOf(ctx.today) ? 'today' : `on ${dateLong(from)}`;
      let t = `There is school ${days}.`;
      const next = (this.pack.calendar || []).filter((e) => e.kind === 'break' && e.scope === 'district' &&
        e.date > isoOf(from)).sort((a, b) => a.date.localeCompare(b.date))[0];
      if (next) {
        const s = fromISO(next.date), e = fromISO(next.endDate) || s;
        t += ` The next break is ${next.title}, ${dateRange(s, e)}.` + this.returnLine(addDays(e, 1), ctx.school);
        src.unshift(next.url);
      }
      return mk(t, 'back_to_school', 'open', src, 0.85);
    }
    if (!back) {
      const first = (this.pack.calendar || []).filter((e) => e.kind === 'first_day' && e.scope === 'district' &&
        e.date > isoOf(from)).sort((a, b) => a.date.localeCompare(b.date))[0];
      if (first) return mk(`${first.title}: ${dateLong(fromISO(first.date))}.`, 'back_to_school', 'first_day', [first.url], 0.9);
      return mk("The calendar I have doesn't show when school starts again. Check the district calendar.",
                'back_to_school', 'unknown', src, 0.4);
    }
    const unsure = back.off.some((x) => x.info.kind === 'check');
    let t = `School is back on ${dateLong(back.date)}${unsure ? ' at the latest. I can\'t tell about every day before it, so check with the district' : ''}.`;
    if (inSession(back.info)) t += ` ${back.info.entry.say}`;
    else if (back.info.kind !== 'regular') t += ` That is ${back.info.kind === 'early_dismissal' ? 'an early dismissal day' : 'a delayed opening'} (${back.info.reason}).`;
    const why = back.off.map((x) => x.info.reason).filter((r, i, a) => r && a.indexOf(r) === i);
    if (why.length) t += ` Until then: ${terminated(why.join('; '))}`;
    if (info.entry) src.unshift(info.entry.url);
    return mk(t, 'back_to_school', 'back', src, 0.9, ctx.school ? ctx.school.id : '');
  };

  /** "How many middle schools are there?" */
  AnswerEngine.prototype.rSchoolList = function (ctx) {
    const all = (this.pack.schools || []).filter((s) => !ctx.level || s.level === ctx.level);
    if (!all.length) return this.rFactSearch(ctx);
    const order = ['elementary', 'middle', 'high'];
    const rank = (l) => (order.indexOf(l) < 0 ? order.length : order.indexOf(l));
    const levels = all.map((s) => s.level).filter((l, i, a) => a.indexOf(l) === i)
      .sort((a, b) => rank(a) - rank(b));
    const lines = levels.map((l) => {
      const here = all.filter((s) => s.level === l).map((s) => s.shortName || s.name);
      return here.length === 1 ? all.find((s) => s.level === l).name
        : `${levelLabel(l, this.levelLabels)}: ${here.length} (${here.join(', ')})`;
    });
    const head = ctx.level ? '' : `${this.districtShort} lists ${all.length} schools:\n`;
    return mk(head + lines.join('\n'), 'school_list', 'list', [this.urls.site], 0.9);
  };

  // ------------------------------------------------------- one named event

  /** The meeting this question names, from eventSubjects in the rules. */
  AnswerEngine.prototype.eventSubject = function (norm) {
    const q = norm.replace(/'/g, '');
    return (this.rules.eventSubjects || []).find((s) => matches(q, s.ask)) || null;
  };

  /** Words of a "when is the next X" question that say what X is. */
  AnswerEngine.prototype.eventWords = function (norm) {
    const skip = ['next', 'upcoming', 'time', 'day', 'date', 'start', 'starts', 'begin', 'begins', 'event', 'events', 'any', 'happening'];
    return tokens(norm).filter((t) => t.length > 2 && !this.stop.has(t) && skip.indexOf(t) < 0);
  };

  /** Calendar entries a question about one event could mean, in date order. */
  AnswerEngine.prototype.eventEntries = function (subject, terms, ctx) {
    if (!subject && !terms.length) return [];
    const rows = (this.pack.calendar || []).filter((e) => {
      const title = String(e.title || '').toLowerCase();
      if (!subject && SCHEDULE_KINDS.indexOf(e.kind) >= 0) return false;
      if (subject ? !subject.titles.some((w) => containsPhrase(title, w))
                  : !terms.every((w) => title.indexOf(w) >= 0)) return false;
      if (e.scope === 'district' || (subject && subject.everySchool)) return true;
      return !!ctx.school && (e.schoolIds || []).indexOf(ctx.school.id) >= 0;
    });
    // Several schools list the same meeting.
    const seen = Object.create(null);
    return rows.sort((a, b) => a.date.localeCompare(b.date) || (a.scope === 'district' ? -1 : 0) - (b.scope === 'district' ? -1 : 0))
      .filter((e) => { const k = subject && subject.everySchool ? e.date : e.date + e.title; return seen[k] ? false : (seen[k] = true); });
  };

  AnswerEngine.prototype.rNextEvent = function (ctx) {
    const subject = ctx.subject, today = isoOf(ctx.today);
    let rows = this.eventEntries(subject, ctx.eventWords.map(staffStem), ctx);
    const when = (e) => `${dateRange(fromISO(e.date), fromISO(e.endDate) || fromISO(e.date))}${e.startTime ? ' at ' + time12(e.startTime) : ''}`;
    const name = subject ? subject.name : `"${ctx.eventWords.join(' ')}"`;
    let t, pick = null;
    if (ctx.date) {
      const a = isoOf(ctx.date.start), b = isoOf(ctx.date.end);
      const on = rows.filter((e) => e.date <= b && (e.endDate || e.date) >= a);
      if (on.length) {
        pick = on[0];
        t = on.slice(0, 5).map((e) => `${e.title}: ${when(e)}.`).join('\n');
      } else {
        t = `No ${name} is on the calendar for ${ctx.date.isRange ? ctx.date.phrase : dateLong(ctx.date.start)}.`;
      }
    }
    const next = rows.filter((e) => (e.endDate || e.date) >= today)[0];
    if (!pick && next) {
      pick = next;
      t = (t ? t + ' ' : '') + (subject ? `The next ${name} on the calendar is ${when(next)}.` : `${next.title}: ${when(next)}.`);
      if (subject && !subject.everySchool) t += ` It is listed as "${next.title}".`;
    } else if (!pick) {
      const last = rows[rows.length - 1];
      t = t || `No ${name} is coming up on the calendar.`;
      t += last ? ` The last one was ${when(last)}.` : " The school's own calendar or main office may know more.";
    }
    const src = [pick ? pick.url : this.urls.events];
    if (!pick && !subject && ctx.eventWords.length) {
      const page = this.factMatches(ctx.eventWords, ctx.school, [], 1)[0];
      const words = page ? `${page.fact.title} ${page.fact.text}`.toLowerCase() : '';
      if (page && containsPhrase(words, ctx.eventWords.join(' '))) {
        t += ` The "${page.fact.title}" page mentions it.`;
        src.unshift(page.fact.url);
      }
    }

    // A meeting that moved is announced, and the calendar is often not changed.
    const terms = tokens(ctx.norm).filter((w) => w.length > 2 && !this.stop.has(w) && w !== 'next');
    const news = this.announcementMatches(terms, ctx.school, 1)[0];
    if (news) {
      const hay = (String(news.title || '') + ' ' + String(news.text || '')).toLowerCase();
      if (terms.filter((w) => containsPhrase(hay, w)).length >= 2) {
        const d = fromISO(news.date);
        t += `\n\nMore recently, on ${d ? fmtDate(d, { month: 'long', day: 'numeric' }) : news.date}, ${this.districtShort} announced:\n${news.text}`;
        src.push(this.urls.feed);
      }
    }
    return mk(t, 'next_event', pick ? 'event' : 'none', src, pick ? 0.88 : 0.5, ctx.school ? ctx.school.id : '');
  };

  /**
   * "List every early dismissal", "what are all the days off this year".
   *
   * Shows the whole school year rather than the next fortnight: someone
   * asking for the list is planning, not checking today. Without this,
   * "list early dismissal days" matched on the words "early dismissal" and
   * was answered as "is TODAY an early dismissal" — a flat, useless no.
   */
  AnswerEngine.prototype.rListOccurrences = function (ctx) {
    const k = ctx.scheduleKind;
    const wanted = k === 'early_dismissal' ? ['early_dismissal', 'single_session']
      : k === 'single_session' ? ['single_session']
      : k === 'delayed_opening' ? ['delayed_opening']
      : k === 'closed' ? ['closed', 'break', 'no_school_students']
      : ['closed', 'break', 'no_school_students', 'early_dismissal', 'single_session', 'delayed_opening'];
    const label = k === 'early_dismissal' ? 'Early dismissal and single session days'
      : k === 'single_session' ? 'Single session days'
      : k === 'delayed_opening' ? 'Delayed openings'
      : k === 'closed' ? 'Days schools are closed'
      : 'Days that are not a normal full day';

    const sid = ctx.school ? ctx.school.id : null;
    const todayKey = isoOf(ctx.today);

    // Schools republish the district's own dates on their calendars, so a
    // districtwide early dismissal appears once for the district and again
    // for each of your children's schools. Collapse by date and title, and
    // let the district's copy win.
    const byKey = new Map();
    // "Holidays in 2028", with this year's calendar in hand.
    const year = namedYear(ctx.norm, ctx.today), sy = year ? 0 : namedSchoolYear(ctx.norm, ctx.today);
    const now = ctx.today.getUTCFullYear() - (ctx.today.getUTCMonth() >= 6 ? 0 : 1);
    const span = year || (sy && sy !== now ? `${sy}-${sy + 1}` : '');
    for (const e of (this.pack.calendar || [])) {
      if (wanted.indexOf(e.kind) < 0) continue;
      if (e.scope !== 'district') {
        if (!sid || (e.schoolIds || []).indexOf(sid) < 0) continue;
      }
      if (year ? +e.date.slice(0, 4) !== year : sy && (e.date < `${sy}-07-01` || e.date >= `${sy + 1}-07-01`)) continue;
      const key = e.date + '|' + (e.title || '').toLowerCase();
      const prev = byKey.get(key);
      if (!prev || (prev.scope !== 'district' && e.scope === 'district')) byKey.set(key, e);
    }
    const rows = [...byKey.values()].sort((a, b) => a.date.localeCompare(b.date));

    if (!rows.length) {
      if (!this.publishesSchoolSchedule) return this.noScheduleAnswer('list_occurrences');
      if (span) {
        return mk(`The calendar I have doesn't list any for ${span}. It runs to ${dateLong(fromISO(this.schoolYearEnd()))}.`,
                  'list_occurrences', 'none', [this.urls.calendar], 0.6);
      }
      return mk('Nothing like that is on the published calendar.',
                'list_occurrences', 'none', [this.urls.calendar], 0.5);
    }

    const upcoming = rows.filter((r) => (r.endDate || r.date) >= todayKey);
    const past = rows.length - upcoming.length;

    const lines = upcoming.map((r) => {
      const s = fromISO(r.date), e = fromISO(r.endDate) || s;
      const d = isoOf(s) === isoOf(e) ? dateShort(s) : `${dateShort(s)}-${dateShort(e)}`;
      return `${d} - ${r.title}`;
    });

    let t;
    if (ctx.counting) {
      // They asked for a number, so lead with the number — for the whole
      // year, which is what "in this school year" means, not just what is
      // left. The list that follows is the part they can still plan around.
      t = `${label}: ${rows.length} on ${span ? 'the calendar for ' + span : "this school year's calendar"}.`;
      t += upcoming.length
        ? ` ${upcoming.length} still to come:\n` + lines.join('\n')
        : ' None left.';
      if (past) t += `\n\n(${past} already passed.)`;
      const from = this.calendarStart();
      const begins = `${ctx.today.getUTCMonth() >= 6 ? ctx.today.getUTCFullYear() : ctx.today.getUTCFullYear() - 1}-10-01`;
      if (from > begins) t += `\n\nMy calendar only starts on ${dateLong(fromISO(from))}, so earlier days are not counted.`;
    } else if (!upcoming.length) {
      t = `${label}: none left this school year.`;
      if (past) t += `\n\n(${past} already passed this school year.)`;
    } else {
      t = `${label} still to come (${upcoming.length}):\n` + lines.join('\n');
      if (past) t += `\n\n(${past} already passed this school year.)`;
    }

    return mk(t, 'list_occurrences', 'list', [this.urls.calendar], 0.92, sid || '');
  };

  AnswerEngine.prototype.rCalendarList = function (ctx) {
    const slot = ctx.date || { start: ctx.today, end: addDays(ctx.today, 13), isRange: true, phrase: 'the next two weeks' };
    const sid = ctx.school ? ctx.school.id : null;
    const a = isoOf(slot.start), b = isoOf(slot.end);

    const rows = (this.pack.calendar || []).filter((e) => {
      const en = e.endDate || e.date;
      if (en < a || e.date > b) return false;
      if (e.scope !== 'district') {
        if (!sid || (e.schoolIds || []).indexOf(sid) < 0) return false;
      }
      return true;
    }).sort((x, y) => x.date.localeCompare(y.date)).slice(0, 12);

    // What has been announced comes first: no calendar has a snow day on it.
    const news = [];
    for (let d = slot.start; isoOf(d) <= b && news.length < 5 && dayDiff(slot.start, d) < 60; d = addDays(d, 1)) {
      const info = this.dayInfo(d, ctx.school);
      if (info.alert && info.kind !== 'regular') news.push(`${dateShort(d)}: ${info.kind === 'check' ? 'check the announcement' : info.kind.replace(/_/g, ' ')} - ${info.reason}`);
    }
    if (!rows.length && news.length) return mk(`${slot.phrase}:\n${news.join('\n')}`, 'calendar_list', 'list', [this.urls.feed], 0.85);
    if (!rows.length) {
      const ends = this.publishesSchoolSchedule && this.schoolYearEnd(ctx.school);
      if (ends && a > ends) return mk(`The calendar I have ends on ${dateLong(fromISO(ends))}, so I can't tell you about ${dateRange(slot.start, slot.end)}.`, 'calendar_list', 'unknown', [this.urls.calendar], 0.5);
      return mk(`Nothing is listed for ${slot.phrase}.`, 'calendar_list', 'none', [this.urls.events], 0.7);
    }
    const lines = rows.map((r) => {
      const s = fromISO(r.date), e = fromISO(r.endDate) || s;
      const d = isoOf(s) === isoOf(e) ? dateShort(s) : `${dateShort(s)}-${dateShort(e)}`;
      return `${d}: ${r.title}`;
    });
    return mk(`${slot.phrase}:\n${news.concat(lines).join('\n')}`, 'calendar_list', 'list', [this.urls.events], 0.85);
  };

  AnswerEngine.prototype.rAbsence = function (ctx) {
    const terms = ['absent', 'absence', 'attendance', 'report', 'phone', 'call', 'secretary', 'email', 'sick'];
    let hits = this.factMatches(terms, ctx.school, ['absent', 'attendance', 'absence'], 2);

    if (ctx.school) {
      // Absence procedure is per school, so only that school's own page will
      // do. A district page that merely mentions "call" or "email" — the
      // parent help desk, say — is not an answer to "who do I call about
      // Lincoln", and neither is another school's attendance page.
      hits = hits.filter((h) => h.fact.schoolId === ctx.school.id);

      if (!hits.length) {
        const c = (this.pack.contacts || []).find((x) => x.schoolId === ctx.school.id);
        if (c && c.phone) {
          let t = `Call the ${ctx.school.name} office to report an absence: ${c.phone}.`;
          if ((c.emails || []).length) t += ` You can also email ${c.emails[0]}.`;
          t += `\nThis is the main office line. Schoolo has no attendance page on file for ${ctx.school.shortName}, though the school may have one.`;
          return mk(t, 'absence_report', 'contact', [c.url], 0.7, ctx.school.id);
        }
      }
    } else if (!hits.length) {
      hits = this.factMatches(terms, ctx.school, [], 2);
    }

    if (!hits.length) {
      // Never a number from somewhere else. This used to fall back to a
      // literal - Edison's switchboard - which for a parent in any other
      // district is not merely useless but wrong, and wrong in a way they
      // would only discover by ringing a stranger. If this district's number
      // is not known, say so.
      const phone = (this.pack.district && this.pack.district.phone) || '';
      const t = phone
        ? `Report an absence by calling your child's school office. ${this.districtShort}'s main number is ${phone}.`
        : "Report an absence by calling your child's school office. I don't have the office numbers for this district yet - they are on the school's own page.";
      return mk(t, 'absence_report', 'fallback', [this.urls.site], 0.35);
    }
    const f = hits[0].fact;
    const excerpt = this.factExcerpt(f, terms);
    let t;
    if (ctx.school) {
      t = `To report an absence at ${ctx.school.name}:\n${excerpt}`;
      // A page about attendance that gives no number still leaves a parent
      // with nobody to call.
      const office = (this.pack.contacts || []).find((x) => x.schoolId === ctx.school.id);
      if (office && office.phone && !/\d{3}[-.\s)]+\d{3}[-.\s]\d{4}|@[a-z0-9]/i.test(excerpt)) {
        t += `\nThe main office is ${office.phone}.`;
      }
    }
    else {
      t = `Absences are reported to your child's own school office. From ${f.title}:\n${excerpt}`;
      t += "\n\nTell me which school and I'll give you that office's number.";
    }
    return mk(t, 'absence_report', 'fact', [f.url], 0.85, ctx.school ? ctx.school.id : '');
  };

  AnswerEngine.prototype.rContact = function (ctx) {
    const d = this.pack.district || {};
    if (ctx.school) {
      const rec = (this.pack.contacts || []).find((c) => c.schoolId === ctx.school.id);
      const lines = [ctx.school.name];
      if (rec) {
        if (rec.address) lines.push(`Address: ${rec.address}`);
        if (rec.phone) lines.push(`Phone: ${rec.phone}`);
        if (rec.fax) lines.push(`Fax: ${rec.fax}`);
        const extra = (rec.phones || []).filter((p) => p !== rec.phone).slice(0, 2);
        if (extra.length) lines.push('Also: ' + extra.join(', '));
        const em = (rec.emails || []).slice(0, 2);
        if (em.length) lines.push('Email: ' + em.join(', '));
      }
      // Only lines that say something. For a district read live there is no
      // address, no phone and no school website, and printing the labels
      // with nothing after them ("Website:") reads as though the app has
      // lost the answer rather than never having had it.
      if (ctx.school.url) lines.push(`Website: ${ctx.school.url}`);
      if (lines.length > 1) {
        return mk(lines.join('\n'), 'contact_info', 'school', [ctx.school.url], 0.88, ctx.school.id);
      }
      const tail = d.phone
        ? `\n\n${this.districtShort}'s main line: ${d.phone}`
        : "\n\nI don't have the office numbers for this district - they are on the school's own page.";
      return mk(lines.join('\n') + tail,
                'contact_info', 'school_partial', [ctx.school.url], 0.6, ctx.school.id);
    }
    const lines = [d.name || this.districtName];
    if (d.phone) lines.push(`Phone: ${d.phone}`);
    if (d.address) lines.push(`Address: ${d.address}`);
    if (d.url) lines.push(`Website: ${d.url}`);
    return mk(lines.join('\n') + "\n\nFor a specific school, name it and I'll give you that office.",
              'contact_info', 'district', [d.url], 0.85);
  };

  // -------------------------------------------------------- announcements

  /** What two posts have to share before they count as the same news. */
  function announcementKey(a) {
    return String(a.text || '').toLowerCase().replace(/\s+/g, ' ').trim().slice(0, 120);
  }

  /**
   * Of two copies of the same announcement, the one worth keeping.
   *
   * The district's own copy wins, because it is the original and it applies
   * to every school. Between two of equal standing, the one posted later -
   * a repost is usually a correction.
   */
  function announcementBeats(a, b) {
    const aDistrict = !a.schoolId, bDistrict = !b.schoolId;
    if (aDistrict !== bDistrict) return aDistrict;
    if (a.date !== b.date) return a.date > b.date;
    return String(a.id) < String(b.id);
  }

  /**
   * The posts that could answer this question: one school's, or everybody's.
   *
   * Deduplicated, because every school reposts the district's announcements
   * under its own feed. Asked what was going on, the app listed the December
   * board meeting twice - once from the district on the 14th and once from
   * Woodrow Wilson on the 16th - which is the same thing the alert layer
   * already learned the hard way about snow days.
   */
  AnswerEngine.prototype.announcementsFor = function (school) {
    const all = this.pack.announcements || [];
    // A district post applies to every school, so it is never filtered out -
    // the alternative is a parent at one school being told there is no news
    // when the district announced something that morning.
    const mine = school ? all.filter((a) => !a.schoolId || a.schoolId === school.id) : all;

    const best = Object.create(null);
    for (const a of mine) {
      const key = announcementKey(a);
      if (!key) continue;
      const prev = best[key];
      if (!prev || announcementBeats(a, prev)) best[key] = a;
    }
    // Sorted here rather than left in whatever order the map produced, so
    // the three engines agree on which post is "first" - announcement
    // matching uses position as its last tiebreaker.
    return Object.keys(best).map((k) => best[k])
      .sort((x, y) => (x.date !== y.date ? (x.date > y.date ? -1 : 1)
                                         : String(x.id).localeCompare(String(y.id))));
  };

  AnswerEngine.prototype.rAnnouncements = function (ctx) {
    const posts = this.announcementsFor(ctx.school)
      .slice()
      .sort((a, b) => b.date.localeCompare(a.date) || String(a.id).localeCompare(String(b.id)));
    const where = ctx.school ? ctx.school.name : this.districtShort;

    if (!posts.length && this.blind) {
      return mk(`Schoolo can't read announcements for ${where}. They're on ${this.blind.where}.`,
                'announcements', 'none', [this.blind.url || this.urls.site], 0.4, ctx.school ? ctx.school.id : '');
    }
    if (!posts.length) {
      return mk(`I haven't got any recent announcements for ${where}. They come from the school's own feed, which needs a connection - and some weeks there simply are none.`,
                'announcements', 'none', [this.urls.feed], 0.4,
                ctx.school ? ctx.school.id : '');
    }

    const shown = posts.slice(0, 4);
    const lines = [shown.length === 1
      ? `The latest for ${where}:`
      : `The latest ${shown.length} for ${where}:`];
    for (const p of shown) {
      const d = fromISO(p.date);
      lines.push('');
      lines.push(`${d ? fmtDate(d, { month: 'long', day: 'numeric' }) : p.date} - ${p.title}${ctx.school && !p.schoolId ? ' (districtwide)' : ''}`);
    }
    if (posts.length > shown.length) {
      lines.push('');
      lines.push(`${posts.length - shown.length} older ones as well.`);
    }
    const a = mk(lines.join('\n'), 'announcements', 'list', [this.urls.feed], 0.8,
                 ctx.school ? ctx.school.id : '');
    a.posts = shown;       // so the app can open the whole of one
    return a;
  };

  /**
   * Announcements that mention what was asked about.
   *
   * The retrieval half, and the more useful one. "When is the board meeting"
   * is not a calendar question - the calendar has no board meetings in it -
   * and it is not a page question either. It is in a post from last Tuesday,
   * which the app was throwing away.
   */
  AnswerEngine.prototype.announcementMatches = function (terms, school, top) {
    const posts = this.announcementsFor(school);
    if (!posts.length || !terms.length) return [];
    const scored = [];
    for (let i = 0; i < posts.length; i++) {
      const p = posts[i];
      const hay = (String(p.title || '') + ' ' + String(p.text || '')).toLowerCase();
      let score = 0;
      for (const t of terms) {
        if (containsPhrase(hay, t)) score += 3;
        else if (hay.indexOf(t) >= 0) score += 1;
      }
      if (score) scored.push({ p: p, score: score, idx: i });
    }
    scored.sort((a, b) => (b.score - a.score) ||
                          b.p.date.localeCompare(a.p.date) ||
                          (a.idx - b.idx));
    return scored.slice(0, top || 2).map((s) => s.p);
  };

  // ---------------------------------------------------------------- staff

  /**
   * Words in front of a name that are not part of it. A parent asks about
   * "Mrs Abrams"; the roster says "Brooke Abrams".
   */
  const HONORIFICS = new Set([
    'mr', 'mrs', 'ms', 'miss', 'mx', 'dr', 'doctor', 'prof', 'professor',
    'sir', 'madam', 'maam', 'coach', 'nurse', 'principal', 'teacher'
  ]);

  /**
   * Enough of a word to match a job title with.
   *
   * "Who teaches science" has to reach a title that reads "Teacher - Science",
   * and "teaches" shares no whole word with it. Cutting the question's word
   * back to its stem - teaches, teaching, teach - and then asking whether the
   * title contains that stem gets there without a list of every verb form.
   *
   * Deliberately crude and deliberately identical in all three engines: the
   * PowerShell and Swift engines answer the same contract file, so a cleverer
   * rule here is a rule that has to be cleverer in exactly the same way twice
   * more.
   */
  /**
   * Role words that say "a person who works here" and nothing more.
   *
   * These cannot carry a match on their own. "Who teaches science" at a school
   * with no science teacher was answering "Alan Reyes is Teacher - Math",
   * because "teach" is in every teacher's title and "science" was simply
   * ignored once something had matched. Where the question names a subject or
   * a job, that is the part that has to be found; these only help rank and
   * only answer by themselves when they are all the question gave
   * ("who are the teachers").
   */
  const STAFF_GENERIC = new Set([
    'teach', 'teacher', 'staff', 'work', 'faculty', 'employee', 'member',
    'people', 'person', 'someone', 'anybody', 'anyone'
  ]);

  /**
   * How far apart two words are: the number of single-letter insertions,
   * deletions or substitutions that turn one into the other.
   *
   * Here because of one letter. A parent asked after "Maria Ramsey"; the
   * roster says "Maria Ramsay". Searching 2,105 names found nothing, twice,
   * and the honest answer - "no one by that name works here" - was wrong
   * about a teacher two corridors away. Exact matching cannot tell a name
   * that is absent from a name that is misremembered, and those need
   * different answers.
   *
   * Gives up as soon as the lengths alone put the words further apart than
   * `max`, which is most of the 2,105 comparisons.
   */
  function editDistance(a, b, max) {
    const al = a.length, bl = b.length;
    if (Math.abs(al - bl) > max) return max + 1;
    let prev = new Array(bl + 1);
    let cur = new Array(bl + 1);
    for (let j = 0; j <= bl; j++) prev[j] = j;
    for (let i = 1; i <= al; i++) {
      cur[0] = i;
      for (let j = 1; j <= bl; j++) {
        const cost = a.charAt(i - 1) === b.charAt(j - 1) ? 0 : 1;
        cur[j] = Math.min(cur[j - 1] + 1, prev[j] + 1, prev[j - 1] + cost);
      }
      const swap = prev; prev = cur; cur = swap;
    }
    return prev[bl];
  }

  /**
   * How wrong a word is allowed to be before it stops being the same name.
   *
   * One letter in a short name, two in a long one. Tight on purpose: at two
   * letters out of five, "Marsh" would reach "Marsha", "Marsa" and "Harsh",
   * and a suggestion that is wrong is worse than no suggestion - the parent
   * goes and emails the wrong teacher.
   */
  function staffNearLimit(len) { return len >= 8 ? 2 : 1; }

  function staffStem(t) {
    const s = String(t || '');
    if (s.length > 4 && /ies$/.test(s)) return s.slice(0, -3) + 'y';
    if (s.length > 5 && /ing$/.test(s)) return s.slice(0, -3);
    if (s.length > 4 && /es$/.test(s)) return s.slice(0, -2);
    if (s.length > 3 && /s$/.test(s) && !/ss$/.test(s)) return s.slice(0, -1);
    return s;
  }

  /** The people the question could be about: one school's, or everybody's. */
  AnswerEngine.prototype.staffFor = function (school) {
    const all = this.pack.staff || [];
    if (!school) return all;
    const mine = all.filter((p) => p.schoolId === school.id);
    // A roster loaded for a district nobody has crawled carries no school id,
    // because a districtwide directory does not say which school anyone is
    // at. Better to search all of it than to answer "nobody works there".
    return mine.length ? mine : all.filter((p) => !p.schoolId);
  };

  /**
   * Who in this list the question is about.
   *
   * Two quite different questions arrive here. "Who is Mrs Abrams" names a
   * person; "who teaches science" names a job. Both are answered from the
   * same rows, so both are scored and the stronger one wins, rather than the
   * engine trying to decide which kind of question it is first and getting it
   * wrong on "who is the science teacher".
   */
  AnswerEngine.prototype.staffMatches = function (norm, school) {
    const people = this.staffFor(school);
    if (!people.length) return { people: [], byName: false };

    const toks = tokens(norm).filter((t) => t.length > 1);
    // Honorifics are dropped from the name side only. They are also job
    // titles: "nurse", "principal" and "teacher" are how a parent asks about
    // somebody they do not know the name of, and stripping them from both
    // sides left "who is the school nurse" matching nothing at all.
    const nameToks = new Set(toks.filter((t) => !HONORIFICS.has(t)));
    const roleToks = toks
      .filter((t) => t.length > 2 && !this.stop.has(t))
      .map(staffStem)
      .filter((t) => t.length > 2);
    const specificToks = roleToks.filter((t) => !STAFF_GENERIC.has(t));

    const scored = [];
    for (const p of people) {
      const first = String(p.first || '').toLowerCase();
      const last = String(p.last || '').toLowerCase();
      const full = String(p.name || '').toLowerCase();
      let name = 0;

      if (full && containsPhrase(norm, full)) name = 100;
      else if (last.length > 2 && nameToks.has(last)) {
        name = (first.length > 2 && nameToks.has(first)) ? 90 : 60;
      } else if (first.length > 2 && nameToks.has(first)) name = 25;

      let role = 0;
      let specificHits = 0;
      const title = String(p.title || '').toLowerCase();
      const dept = String(p.department || '').toLowerCase();
      for (const t of roleToks) {
        let add = 0;
        if (title.indexOf(t) >= 0) add = 10;
        else if (dept.indexOf(t) >= 0) add = 8;
        if (!add) continue;
        role += add;
        if (!STAFF_GENERIC.has(t)) specificHits++;
      }
      // The question named a subject or a job: that is the part that has to
      // have been found.
      if (specificToks.length && !specificHits) role = 0;

      // The roster position is kept as a tiebreaker. Two people can score
      // identically - "who is mr tate" finds both Tates with nothing to
      // separate them - and JavaScript's sort is stable where Swift's is
      // not, so without an explicit tiebreaker the three engines would
      // disagree about the order and the contract file would be unpassable
      // for one of them.
      if (name || role) scored.push({ p: p, name: name, role: role, idx: scored.length });
    }
    if (!scored.length) return { people: [], byName: false };

    const bestName = Math.max.apply(null, scored.map((s) => s.name));
    // A name is only a name if it is a surname or better. One shared first
    // name ("who is the art teacher, is it Dawn?") is not enough to answer
    // about a person.
    if (bestName >= 60) {
      const hits = scored.filter((s) => s.name === bestName)
        .sort((a, b) => (b.role - a.role) || (a.idx - b.idx));
      return { people: hits.map((s) => s.p), byName: true };
    }

    const bestRole = Math.max.apply(null, scored.map((s) => s.role));
    if (!bestRole) return { people: [], byName: false };
    // "Who is the principal" means the principal, not the first of four
    // assistant principals in the alphabet.
    const DEPUTY = /\b(assistant|asst|vice|deputy)\b/;
    const deputy = (p) => (DEPUTY.test(String(p.title || '').toLowerCase()) && !DEPUTY.test(norm) ? 1 : 0);
    // Alphabetical, then roster position. The three engines each use their
    // own string comparison here, which agree on plain letters and could
    // differ on accented ones - two people at one school, tied on score, with
    // names separated only by an accent would list in a different order on an
    // iPhone than in a browser. Order only, never which people; not worth a
    // comparator written out three times to fix.
    const hits = scored.filter((s) => s.role === bestRole)
      .sort((a, b) => (deputy(a.p) - deputy(b.p)) ||
                      String(a.p.name).localeCompare(String(b.p.name)) || (a.idx - b.idx));
    return { people: hits.map((s) => s.p), byName: false };
  };

  /**
   * Does the question name a particular person on the roster, first name and
   * surname both?
   *
   * The routing guard's test, and stricter than the resolver's on purpose. A
   * surname by itself is an ordinary word: Edison's staff include a Day, a
   * Marsh, a Winter and a Church, so "is there school on a snow day" or
   * "what time does the winter concert start" would be dragged off to the
   * staff list by a surname match alone. Requiring both halves of a name
   * costs nothing - a parent asking after somebody by surname only usually
   * says "Mrs" or "the teacher" too, and those route here by wording - and it
   * removes the whole class of accident.
   */
  AnswerEngine.prototype.staffNamesSomeone = function (norm, school) {
    const people = this.staffFor(school);
    if (!people.length) return false;
    const toks = new Set(tokens(norm).filter((t) => t.length > 1 && !HONORIFICS.has(t)));
    for (const p of people) {
      const full = String(p.name || '').toLowerCase();
      if (full && containsPhrase(norm, full)) return true;
      const first = String(p.first || '').toLowerCase();
      const last = String(p.last || '').toLowerCase();
      if (first.length > 2 && last.length > 2 && toks.has(first) && toks.has(last)) return true;
    }
    return false;
  };

  /**
   * People whose name is nearly, but not quite, one of the words asked about.
   *
   * Only ever consulted once the ordinary match has found nobody, so a
   * suggestion cannot displace a real answer - at worst it turns a flat "no"
   * into a question. At most three, best first, because a list of six
   * possible spellings is no more use than none.
   */
  AnswerEngine.prototype.staffNearMisses = function (norm, school) {
    const people = this.staffFor(school);
    if (!people.length) return [];
    const toks = tokens(norm).filter((t) =>
      t.length >= 4 && !HONORIFICS.has(t) && !this.stop.has(t) && !STAFF_GENERIC.has(t));
    if (!toks.length) return [];

    const out = [];
    for (let i = 0; i < people.length; i++) {
      const p = people[i];
      // Surnames only. First names are interchangeable in a way surnames are
      // not: "Maria" is one letter from "Marta", so asking after Maria Ramsey
      // suggested Marta Villa, a science teacher with nothing to do with
      // anything. A surname one letter out is a misspelling; a first name one
      // letter out is usually a different person.
      const last = String(p.last || '').toLowerCase();
      if (last.length < 4) continue;
      let best = 99;
      for (const t of toks) {
        const lim = staffNearLimit(t.length);
        const d = editDistance(t, last, lim);
        if (d <= lim && d < best) best = d;
      }
      if (best <= 2) out.push({ p: p, d: best, idx: i });
    }
    out.sort((a, b) => (a.d - b.d) || (a.idx - b.idx));
    return out.slice(0, 3).map((x) => x.p);
  };

  /** How a person reads on one line: "Brooke Abrams - Teacher - English". */
  function staffLine(p) {
    const bits = [String(p.name || '')];
    if (p.title) bits.push(String(p.title));
    else if (p.department) bits.push(String(p.department));
    return bits.join(' - ');
  }

  /**
   * Where to go for a staff member's email address, and why the app has not
   * got it.
   *
   * Edison publishes an address for 156 of its 2,105 staff: two elementary
   * schools fill the field in, and its high school has set all 275 of its
   * entries to "hidden". Carrying the few that exist would mean the app
   * answers for some teachers and not others with no way for a parent to tell
   * which, and it would mean shipping a list of educators' addresses that the
   * district could no longer change. The school's own page is current and is
   * theirs; that is where this sends people.
   */
  AnswerEngine.prototype.staffContactTail = function (school) {
    const lines = [`I don't carry staff email addresses - most ${this.districtShort} schools do not publish them, and the ones that do keep them on their own page, where they stay current.`];
    const rec = school ? (this.pack.contacts || []).find((c) => c.schoolId === school.id) : null;
    if (rec && rec.phone) {
      lines.push(`The ${school.name} office is ${rec.phone} and will pass on a message.`);
    } else if ((this.pack.district || {}).phone) {
      lines.push(`${this.districtShort}'s main line is ${this.pack.district.phone}.`);
    }
    if (school && school.url) lines.push(`Staff list: ${school.url}`);
    return lines.join('\n');
  };

  AnswerEngine.prototype.rStaffLookup = function (ctx) {
    const school = ctx.school;
    const people = this.staffFor(school);
    const where = school ? school.name : this.districtName;
    const asksContact = /\b(e-?mail|email|phone|number|contact|reach|call)\b/.test(ctx.norm);

    // Nothing loaded. Said plainly, because it fixes itself: the roster is
    // fetched for the saved school and then answers offline.
    if (!people.length && this.pack.handMade) {
      const c = (this.pack.contacts || []).find((x) => school && x.schoolId === school.id) || {};
      return mk(`Schoolo doesn't have a staff list for ${where}.` + (c.phone ? ` The office is ${c.phone}.` : ' Name the school and I can give you its office.'),
                'staff_lookup', 'no_roster', [school ? school.url : this.urls.site], 0.4, school ? school.id : '');
    }
    if (!people.length) {
      const t = school
        ? `I haven't got ${where}'s staff list yet. It comes from the school's own directory and needs a connection the first time; after that I can answer from it with no signal.`
        : "Tell me which school and I'll look up who works there.";
      return mk(t, 'staff_lookup', 'no_roster', school ? [school.url] : [], 0.4,
                school ? school.id : '');
    }

    const hit = this.staffMatches(ctx.norm, school);

    if (!hit.people.length) {
      const near = this.staffNearMisses(ctx.norm, school);
      const head = `No one matching that is in ${where}'s staff list, and I have all ${people.length} people on it.`;
      const lines = [head];
      if (near.length === 1) {
        lines.push('');
        lines.push(`Did you mean ${staffLine(near[0])}?`);
      } else if (near.length > 1) {
        lines.push('');
        lines.push('Did you mean one of these?');
        for (const q of near) lines.push('- ' + staffLine(q));
      } else {
        // Nothing close either. Then the two things that are actually likely.
        lines[0] = head + ' The name may be spelt differently, or they may be at another school.';
      }
      if (asksContact) { lines.push(''); lines.push(this.staffContactTail(school)); }
      return mk(lines.join('\n'),
                'staff_lookup', near.length ? 'did_you_mean' : 'not_found',
                school ? [school.url] : [], near.length ? 0.6 : 0.55,
                school ? school.id : '');
    }

    if (hit.byName) {
      const p = hit.people[0];
      const lines = [];
      const role = p.title || p.department;
      lines.push(role ? `${p.name} is ${role} at ${where}.` : `${p.name} is on ${where}'s staff list.`);
      if (p.title && p.department && p.title.toLowerCase().indexOf(p.department.toLowerCase()) < 0) {
        lines.push(`Department: ${p.department}`);
      }
      // Two people can share a surname: both get named rather than the app
      // picking one and sounding certain.
      if (hit.people.length > 1) {
        lines.push('');
        lines.push(`${hit.people.length} people there match that name:`);
        for (const q of hit.people.slice(0, 6)) lines.push('- ' + staffLine(q));
      }
      if (asksContact) { lines.push(''); lines.push(this.staffContactTail(school)); }
      return mk(lines.join('\n'), 'staff_lookup', 'person',
                school ? [school.url] : [], 0.85, school ? school.id : '');
    }

    // "Who is the school nurse" has one answer, and a list of one reads like
    // the app could not quite manage a sentence.
    if (hit.people.length === 1) {
      const p = hit.people[0];
      const role = p.title || p.department;
      const lines1 = [role ? `${p.name} is ${role} at ${where}.`
                           : `${p.name} is on ${where}'s staff list.`];
      if (asksContact) { lines1.push(''); lines1.push(this.staffContactTail(school)); }
      return mk(lines1.join('\n'), 'staff_lookup', 'role',
                school ? [school.url] : [], 0.85, school ? school.id : '');
    }

    const shown = hit.people.slice(0, 8);
    const lines = [];
    lines.push(`${hit.people.length} people at ${where} match:`);
    for (const p of shown) lines.push('- ' + staffLine(p));
    if (hit.people.length > shown.length) {
      lines.push(`...and ${hit.people.length - shown.length} more.`);
    }
    if (asksContact) { lines.push(''); lines.push(this.staffContactTail(school)); }
    return mk(lines.join('\n'), 'staff_lookup', 'role',
              school ? [school.url] : [], 0.8, school ? school.id : '');
  };

  AnswerEngine.prototype.rFactSearch = function (ctx) {
    const all = tokens(ctx.norm).filter((t) => t.length > 2);
    let terms = all.filter((t) => !this.stop.has(t) && t !== 'next' && t !== 'upcoming');
    if (!terms.length) terms = all;
    if (!terms.length) {
      return mk('Ask me about school hours, closings, the calendar, absences, buses, meals or policies.',
                'fact_search', 'empty', [], 0.1);
    }
    const hits = this.factMatches(terms, ctx.school, [], 3);

    // Before giving up, the announcements. "When is the board meeting" is in
    // a post from last Tuesday and on no page anywhere - the district's own
    // site does not list board meetings, it announces them. A crawl of pages
    // can never answer it; the feed can, and the app is already reading it.
    if (!hits.length) {
      const news = this.announcementMatches(terms, ctx.school, 2);
      if (news.length) {
        const lines = [];
        for (const p of news) {
          const d = fromISO(p.date);
          if (lines.length) lines.push('');
          lines.push(`${this.districtShort} announced this on ${d ? fmtDate(d, { month: 'long', day: 'numeric' }) : p.date}:`);
          lines.push(p.text);
        }
        return mk(lines.join('\n'), 'announcements', 'match',
                  [this.urls.feed], 0.7, ctx.school ? ctx.school.id : '');
      }
    }

    if (!hits.length) {
      // Two different answers, because they are two different situations.
      // "I looked and it isn't there" and "nobody has read this district's
      // pages" both end in no answer, but only one of them is the parent's
      // fault for asking oddly, and telling them to reword when there is
      // nothing to search would waste their morning.
      const where = this.urls.site || "the district's website";
      const office = ((this.pack.contacts || []).find((x) => ctx.school && x.schoolId === ctx.school.id) || {}).phone;
      const t = this.pack.handMade
        ? `Schoolo doesn't have that for ${ctx.school ? ctx.school.name : this.districtName} yet. Check ${where}${office ? `, or call the office at ${office}` : ''}.`
        : (this.pack.facts && this.pack.facts.length)
        ? "I couldn't find that in the district's published pages. Try rewording, or check " + where
        : "I don't have " + this.districtShort + "'s pages - only its calendar and its closings. "
          + 'For policies, school hours and office numbers, check ' + where + '.';
      return mk(t, 'fact_search', 'none', [this.urls.site], 0.15);
    }
    const f = hits[0].fact;
    let t = `${f.title}:\n${this.factExcerpt(f, terms)}`;
    const srcs = [f.url];
    if (hits.length > 1) {
      const rest = hits.slice(1);
      t += '\n\nAlso relevant: ' + rest.map((h) => h.fact.title).join('; ') + '.';
      rest.forEach((h) => srcs.push(h.fact.url));
    }

    // A page can be right when it was crawled and wrong this morning. Asked
    // when the board meeting is, the app found the page listing the year's
    // meeting dates - correct, published, and overtaken four days ago by an
    // announcement moving December's from the 22nd to the 17th. The page
    // answer stays, because it is usually the fuller one, and the newer
    // thing is added underneath rather than silently replacing it.
    //
    // Two matched words at least: one is a coincidence, and an unrelated
    // announcement bolted onto a good answer is worse than none.
    const newer = this.announcementMatches(terms, ctx.school, 1);
    if (newer.length) {
      const p = newer[0];
      const hay = (String(p.title || '') + ' ' + String(p.text || '')).toLowerCase();
      let strong = 0;
      for (const term of terms) if (containsPhrase(hay, term)) strong++;
      if (strong >= 2) {
        const d = fromISO(p.date);
        t += `\n\nMore recently, on ${d ? fmtDate(d, { month: 'long', day: 'numeric' }) : p.date}, ${this.districtShort} announced:\n${p.text}`;
        srcs.push(this.urls.feed);
      }
    }

    return mk(t, 'fact_search', 'fact', srcs, Math.min(0.8, 0.35 + 0.1 * hits[0].score));
  };

  // ----------------------------------------------- before anything else

  /**
   * Somebody who may be in danger, or may hurt themselves. The app is a
   * calendar with a question box, and children use it too, so this goes ahead
   * of every other answer, in every district. The words are in the rules
   * file. Null for everything else.
   */
  AnswerEngine.prototype.safetyAnswer = function (query) {
    const cfg = this.rules.safety;
    if (!cfg) return null;
    const raw = String(query || '').toLowerCase();
    const q = normalize(foldAccents(raw)).replace(/'/g, '');
    const hit = (g) => (g.patterns || []).some((p) => matches(q, p)) ||
                       (g.raw || []).some((w) => raw.indexOf(w) >= 0);
    const group = hit(cfg.selfHarm) ? cfg.selfHarm
      : !matches(q, cfg.not) && hit(cfg.danger) ? cfg.danger : null;
    if (!group) return null;
    let t = group.text;
    if (this.languageOf(query) === 'es' || /\bquier[oe]\b/.test(q)) t = cfg.es + '\n\n' + t;
    return mk(t, 'safety', 'safety', [], 1);
  };

  /** Drops accents: "ma\u00f1ana" is typed both ways. */
  function foldAccents(s) {
    return String(s || '').normalize('NFD').replace(/[\u0300-\u036f]/g, '');
  }

  /** 'es', 'zh', 'other', or '' for a question this app can read. */
  AnswerEngine.prototype.languageOf = function (query) {
    const cfg = this.rules.languages;
    if (!cfg) return '';
    const raw = String(query || '').toLowerCase();
    const words = tokens(foldAccents(raw));
    const foreign = (raw.match(/[\u0370-\u1dff\u2e80-\ud7ff\uf900-\ufaff]/g) || []).length;
    if (foreign >= 2 && foreign >= words.length) {
      return /[\u4e00-\u9fff]/.test(raw) && !/[\u3040-\u30ff\uac00-\ud7af]/.test(raw) ? 'zh' : 'other';
    }
    if (/[\u1ea0-\u1eff]/.test(raw)) return 'other';
    if (words.some((w) => cfg.english.indexOf(w) >= 0)) return '';
    const hits = words.filter((w) => cfg.spanish.indexOf(w) >= 0);
    return hits.length >= 2 && hits.length * 2 >= words.length &&
           hits.some((w) => cfg.weak.indexOf(w) < 0) ? 'es' : '';
  };

  // ---------------------------------------------------------------- entry

  /**
   * Is this question leaning on the one before it?
   * Either it opens like a follow-up ("what about Tuesday", "and Friday?"),
   * or it is too short to stand alone ("what time?", "Lincoln?").
   */
  /**
   * Does this question name a topic of its own?
   *
   * "What about Tuesday?" does not — it is pure reference, and means whatever
   * the last question meant. "What about transportation?" does, and must not
   * be answered as if it were still about school closing times.
   *
   * Anything left after removing filler, dates and school names counts.
   */
  AnswerEngine.prototype.namesOwnTopic = function (norm) {
    const dateish = new Set(
      Object.keys(this.rules.dateWords || {})
        .concat(Object.keys(this.rules.weekdays || {}))
        .concat(Object.keys(this.rules.months || {}))
        .concat(['week', 'weekend', 'month', 'day', 'today', 'tomorrow', 'next', 'this', 'last'])
    );
    const schoolWords = new Set(tokens(String((this.pack.district || {}).name || "").toLowerCase()).concat(["us", "we", "here", "ours", "mine"]));
    for (const s of (this.pack.schools || [])) {
      for (const term of [s.name, s.shortName].concat(s.aliases || [])) {
        for (const w of tokens(String(term).toLowerCase())) schoolWords.add(w);
      }
    }
    for (const w of tokens(norm)) {
      if (this.stop.has(w)) continue;
      if (dateish.has(w)) continue;
      if (schoolWords.has(w)) continue;
      if (/^\d+(st|nd|rd|th)?$/.test(w)) continue;
      return true;
    }
    return false;
  };

  /** The question with the words for its day taken out. */
  function withoutPhrase(norm, phrase) {
    if (!phrase) return norm;
    const pat = '(^|[^a-z0-9])' + escapeRe(phrase).replace(/ /g, "\\s+").replace(/s(?=$|\\s)/g, "'?s'?") + '(?=[^a-z0-9]|$)';
    return norm.replace(new RegExp(pat), '$1 ').replace(/\s+/g, ' ').trim();
  }

  function isFollowUpQuery(norm) {
    if (/^(what|how) about\b/.test(norm)) return true;
    if (/^(and|but|ok|okay|so)\b/.test(norm)) return true;
    if (/^what if\b/.test(norm)) return true;
    if (/^(then|also)\b/.test(norm)) return true;
    const words = tokens(norm);
    if (words.length <= 3 &&
        !/\b(is|are|do|does|can|when|where|who|how)\b.*\b(school|open|closed)\b/.test(norm)) {
      return true;
    }
    return false;
  }

  // ---------------------------------------------------- what parents ask
  const PARENT_ANSWER = 'parent_answer:';

  /**
   * The answer from the rules file's `parentAnswers`, or null.
   *
   * These are questions the monthly collection cannot answer, because the
   * answer sits in a handbook or a fold-out section it does not read. They go
   * first: before them, "when does the late bus leave" was answered "Saturday
   * is a Saturday, so there is no school".
   *
   * @param topicId  use this topic whatever the question says: a follow-up
   *                 like "what about JPS?" carries no topic of its own.
   */
  AnswerEngine.prototype.pickParentAnswer = function (ctx, topicId) {
    // A district typed in by hand brings its own answers with it.
    const cfg = this.pack.parentAnswers ? this.ownAnswers() : this.rules.parentAnswers;
    const home = (this.pack.district || {}).orgId;
    if (!cfg || !home || cfg.districtId !== home) return null;
    const q = ctx.norm.replace(/'/g, '');
    // "Is there school the day after the dance" is about the calendar.
    const ordinary = (cfg.ordinary || []).some((p) => matches(q, p));
    for (const t of (cfg.topics || [])) {
      if (topicId) {
        if (t.id !== topicId) continue;
      } else {
        if (ordinary && !t.always) continue;
        if (!(t.patterns || []).some((p) => matches(q, p))) continue;
        if ((t.not || []).some((p) => matches(q, p))) continue;
      }
      const level = ctx.school ? ctx.school.level : (ctx.level || '');
      const pick = (t.answers || []).find((a) => {
        if (a.schools && !(ctx.school && a.schools.indexOf(ctx.school.id) >= 0)) return false;
        if (a.levels && a.levels.indexOf(level) < 0) return false;
        return ctx.school || !/\{(school|phone)\}/.test(a.text);
      });
      // Nothing for this school: a later, more general topic may have it.
      if (pick) return { topic: t, answer: pick };
    }
    return null;
  };

  /**
   * This district's own answers, in the shape of the rules file's.
   *
   * What a question looks like is the same everywhere, so a topic with no
   * patterns of its own takes them from the topic of that name in the rules.
   * A question the rules know and this district has not answered is told so:
   * falling through would search the calendar for "late bus".
   */
  AnswerEngine.prototype.ownAnswers = function () {
    if (this._own) return this._own;
    const mine = this.pack.parentAnswers, shared = this.rules.parentAnswers || {};
    const rest = (mine.otherwise || []).map((text) => ({ text: text, notPublished: true }));
    const topics = (mine.topics || []).map((t) => {
      const like = (shared.topics || []).find((x) => x.id === t.id) || {};
      return { id: t.id, always: t.always || like.always, patterns: (t.patterns || like.patterns || []).concat(t.also || []),
        not: t.not || (t.patterns ? [] : like.not) || [], calendar: t.calendar, answers: (t.answers || []).concat(rest) };
    });
    for (const t of (shared.topics || [])) {
      if (!rest.length || /^club_/.test(t.id) || topics.some((x) => x.id === t.id)) continue;
      topics.push({ id: t.id, always: false, patterns: t.patterns, not: t.not, answers: rest });
    }
    this._own = { districtId: mine.districtId, ordinary: shared.ordinary || [], topics: topics };
    return this._own;
  };

  /** The next calendar entries whose title has one of these words. */
  AnswerEngine.prototype.parentDates = function (words, ctx) {
    const today = isoOf(ctx.today);
    const mine = (this.pack.calendar || []).filter((e) => {
      const title = String(e.title || '').toLowerCase();
      if (!words.some((w) => title.indexOf(w) >= 0)) return false;
      if (e.scope === 'district') return true;
      return !!ctx.school && (e.schoolIds || []).indexOf(ctx.school.id) >= 0;
    }).sort((a, b) => (a.date < b.date ? -1 : a.date > b.date ? 1 : 0));
    const line = (e) => {
      const d = dateLong(fromISO(e.date));
      return e.startTime ? `${e.title}: ${d}, ${time12(e.startTime)}.` : `${e.title}: ${d}.`;
    };
    const next = mine.filter((e) => (e.endDate || e.date) >= today).slice(0, 4);
    if (next.length) return next.map(line).join('\n');
    if (!mine.length) return '';
    return 'Nothing more is on the calendar right now. The last one was ' + line(mine[mine.length - 1]);
  };

  AnswerEngine.prototype.rParentAnswer = function (ctx, found) {
    const a = found.answer;
    const c = ctx.school ? (this.pack.contacts || []).find((x) => x.schoolId === ctx.school.id) : null;
    let text = String(a.text)
      .replace(/\{school\}/g, ctx.school ? ctx.school.shortName : '')
      .replace(/\{phone\}/g, (c && c.phone) || (this.pack.district || {}).phone || '');
    const dates = found.topic.calendar && !a.until ? this.parentDates(found.topic.calendar, ctx) : '';
    if (dates) text = dates + '\n' + text;
    if (a.until && isoOf(ctx.today) > a.until) {
      text = 'This was true for the 2026-27 school year and may have changed since.\n' + text;
    }
    const sources = [a.url].concat(a.more || []);
    if (a.source) {
      text += `\nFrom ${a.source}, read ${dateLong(fromISO(a.read)).replace(/^[A-Za-z]+, /, '')}.`;
    } else {
      sources.push((c && c.url) || (this.pack.district || {}).url);
    }
    // Something the school posted since beats a page read weeks ago.
    const terms = tokens(ctx.norm).filter((t) => t.length > 2 && !this.stop.has(t));
    const heard = this.announcementMatches(terms, ctx.school, 1)[0];
    if (heard) {
      const hay = (String(heard.title || '') + ' ' + String(heard.text || '')).toLowerCase();
      const strong = terms.filter((t) => containsPhrase(hay, t)).length;
      if (strong >= 2 || strong === terms.length) {
        const d = fromISO(heard.date);
        text += `\n\nMore recently, on ${d ? fmtDate(d, { month: 'long', day: 'numeric' }) : heard.date}, ${this.districtShort} announced:\n${heard.text}`;
        sources.push(this.urls.feed);
      }
    }
    return mk(text, 'parent_answer', 'fact', sources, a.notPublished ? 0.6 : 0.9,
      ctx.school ? ctx.school.id : '');
  };

  /**
   * @param previous  what the last question settled on, from the previous
   *                  answer's `context`. Lets "what time?" mean "what time on
   *                  the day we were just talking about".
   */
  AnswerEngine.prototype.answer = function (query, today, defaultSchoolId, previous) {
    // Said the same whoever it is about, and read from the words as typed.
    if (this.safetyAnswer(query) || this.languageOf(query)) return this.answerHere(query, today, defaultSchoolId, previous);
    const there = this.others.length ? this.elsewhere(normalize(query), previous) : null;
    if (!there) return this.answerEach(query, today, defaultSchoolId, previous);
    const a = this.answerFrom(there, there.both ? there.there : query, today, previous);
    if (!there.both) return a;
    // "Is there school at Edison High and Edison Academy": one of each.
    const b = this.answerEach(there.here, today, defaultSchoolId, previous && previous.elsewhere && !previous.both ? Object.assign({}, previous, { schoolId: '', schoolIds: null }) : previous);
    return Object.assign(b, { answer: `${b.answer}\n\n${a.answer}`, intent: 'two_districts', kind: 'both',
      sources: b.sources.concat(a.sources.filter((s) => b.sources.indexOf(s) < 0)), confidence: Math.min(a.confidence, b.confidence),
      context: Object.assign({}, b.context, { elsewhere: a.elsewhere, both: true, there: a.context }) });
  };

  /**
   * "Are JPS and Edison High open on Friday" was answered for one of them,
   * and nothing said that the other had been left out. Each school that a
   * question names gets its own answer.
   */
  AnswerEngine.prototype.answerEach = function (query, today, defaultSchoolId, previous) {
    const norm = normalize(query), named = this.schoolsNamed(norm);
    const all = this.pack.schools || [];
    let who = named.map((n) => n.school);
    if (!named.length && previous && previous.schoolIds && isFollowUpQuery(norm) && !this.namesHere(norm).length) who = all.filter((s) => previous.schoolIds.indexOf(s.id) >= 0);
    if (who.length < 2 || !(named.length ? joined(norm, named) : true)) return this.answerHere(query, today, defaultSchoolId, previous);
    const asked = who.slice(0, 4), said = [];
    let out = null;
    for (const s of asked) {
      const q = named.length ? cutNames(norm, named.filter((n) => n.school.id !== s.id).map((n) => n.by)) : norm;
      const a = this.answerHere(q, today, s.id, previous && Object.assign({}, previous, { schoolId: s.id, schoolIds: null }));
      const same = said.find((x) => x.a.answer === a.answer);
      if (same) same.who.push(s); else said.push({ a: a, who: [s] });
      out = out || a;
    }
    const line = (x) => (said.length > 1 && !x.who.some((s) => [s.name, s.shortName].some((n) => n && x.a.answer.indexOf(n) >= 0))
      ? `${x.who.map((s) => s.shortName || s.name).join(' and ')}: ${x.a.answer}` : x.a.answer);
    let t = said.map(line).join('\n\n');
    if (who.length > asked.length) t += `\n\nThat is ${asked.length} of the ${who.length} schools you named. Ask again about ${listNames(who.slice(4).map((s) => s.shortName || s.name))}.`;
    return Object.assign({}, out, { answer: t, kind: said.every((x) => x.a.kind === out.kind) ? out.kind : 'both',
      sources: said.reduce((l, x) => l.concat(x.a.sources.filter((u) => l.indexOf(u) < 0)), []),
      confidence: Math.min.apply(null, said.map((x) => x.a.confidence)), schoolId: '',
      context: Object.assign({}, out.context, { schoolId: '', schoolIds: asked.map((s) => s.id) }) });
  };

  /** "JPS and Edison High", not "transfer from JPS to Edison High" or "the JPS game at Edison High". */
  function joined(norm, named) {
    if (/\b(transfer\w*|games?|play(?:s|ing)?|against|versus|vs|from .* to|between|move|moving|far|distance|directions?|walk)\b/.test(norm)) return false;
    for (let i = 1; i < named.length; i++) {
      const between = norm.slice(named[i - 1].at + named[i - 1].by.length + 1, named[i].at + 1).replace(/[a-z0-9]$/, '') + ' ';
      if (!/(^|[^a-z])(and|or|nor|plus|but|than|what about|how about)(?![a-z])|[,&/]/.test(between) && /[a-z]/.test(between.replace(/\b(high|middle|elementary|primary|intermediate)?\s*schools?\b/g, ''))) return false;
    }
    return true;
  }

  AnswerEngine.prototype.answerHere = function (query, today, defaultSchoolId, previous) {
    const norm = normalize(query);
    const t = today || this.today();

    const urgent = this.safetyAnswer(query);
    if (urgent) { urgent.debug = { resolver: 'safety' }; return urgent; }
    const lang = this.languageOf(query);
    if (lang) {
      const a = mk(this.rules.languages[lang], 'language', lang, [this.urls.site], 0.9);
      a.debug = { resolver: 'language' };
      return a;
    }

    if (!norm) {
      const a = mk('Ask me anything about ' + this.allSchoolsLabel + ' - hours, closings, the calendar, absences.', 'empty', 'empty', [], 0);
      a.debug = { resolver: 'empty' };
      return a;
    }

    const slip = this.noSuchDate(norm, t);
    if (slip) {
      const a = mk(slip, 'no_such_date', 'none', [], 0.9);
      a.debug = { resolver: 'no_such_date' };
      return a;
    }

    const other = this.stranger(norm);
    if (other) {
      const a = this.strangerAnswer(other);
      a.debug = { resolver: 'other_district' };
      return a;
    }

    // The day first: "MLK Day" is a holiday, not a question about MLK school.
    const usual = (this.pack.schools || []).find((s) => s.id === defaultSchoolId) || null;
    const date = this.resolveDate(norm, t, this.resolveSchool(norm) || usual);
    const rest = date ? withoutPhrase(norm, date.phrase) : norm;
    if (!date) {
      const was = this.resolveDay(norm, t, this.resolveSchool(norm) || usual);
      const edge = !!was && /^(?:the )?day (?:before|after) /.test(was.phrase);
      if (this.gone(was, norm, t) && (edge || !this.resolveBreak(norm))) {
        const a = mk(`${edge ? 'That day' : 'The next ' + titleCase(was.phrase)} isn't on the calendar yet. The last one was ${dateLong(was.start)}.`, 'school_status', 'none', [this.urls.calendar], 0.7);
        a.debug = { resolver: 'school_status' };
        return a;
      }
    }

    // "When do middle schools get out", from a parent whose saved school is an
    // elementary: the question is about the middle schools, and the saved
    // school's half day is not theirs.
    const level = this.resolveLevel(norm);
    const fits = (s) => !!s && !(level && s.level && s.level !== level);
    const school = this.resolveSchool(date && date.holiday ? rest : norm) || (fits(usual) ? usual : null);

    // The Early Learning Center is not "early" anything.
    const plainNorm = norm.replace(/(^|[^a-z])early (learning|childhood)(?![a-z])/g, '$1$2');
    const ctx = {
      query: query, norm: norm, today: t, school: school,
      level: level,
      date: date,
      scheduleKind: this.resolveScheduleKind(plainNorm),
      break_: this.resolveBreak(norm),
      counting: this.asksForCount(norm)
    };

    // "Is there school tomorrow?" then "what time?" is one conversation, not
    // two unrelated questions. A follow-up borrows whatever the last question
    // settled and this one leaves out.
    const followUp = isFollowUpQuery(norm);
    if (previous) {
      // "and the 27th?" means the 27th of the month we were just discussing.
      if (!ctx.date && previous.dateStart) {
        const ord = /(?:^|[^0-9])(\d{1,2})(?:st|nd|rd|th)(?![a-z0-9])/.exec(norm);
        const prev = fromISO(previous.dateStart);
        if (ord && prev) {
          const day = +ord[1];
          const cand = anchor(prev.getUTCFullYear(), prev.getUTCMonth() + 1, day);
          if (cand.getUTCDate() === day) {
            ctx.date = { start: cand, end: cand, isRange: false, phrase: ord[1] };
          }
        }
      }
      if (!ctx.date && followUp && previous.dateStart) {
        ctx.date = {
          start: fromISO(previous.dateStart),
          end: fromISO(previous.dateEnd) || fromISO(previous.dateStart),
          isRange: !!previous.dateIsRange,
          phrase: previous.datePhrase || ''
        };
      }
      // The school the last question named, for half a question, or one about
      // "it". A whole question is about the school they chose, or all of them.
      const said = !!this.resolveSchool(date && date.holiday ? rest : norm);
      if (!said && previous.schoolId && !this.namesHere(norm).length && (previous.named ? followUp || /\b(it|its|they|their|them|that school|same school)\b/.test(norm) : !ctx.school && followUp)) {
        const last = (this.pack.schools || []).find((s) => s.id === previous.schoolId);
        if (fits(last)) { ctx.school = last; ctx.kept = true; }
      }
      ctx.named = said || !!ctx.kept;
    }

    if (!ctx.date) {
      const ord = capture(norm, '(?:^|[^a-z0-9])the (\\d{1,2})(?:st|nd|rd|th)(?![a-z0-9])(?!\\s+(?:grade|grader|period|street|st|ave|avenue|quarter|marking|day|week|time|floor|annual)s?(?![a-z]))');
      const d = ord && this.nextDayOfMonth(+ord[1], t);
      if (d) ctx.date = { start: d, end: d, isRange: false, phrase: `the ${+ord[1]}` };
    }

    const scores = this.intentScores(plainNorm);
    const top = scores[0];
    let resolver = (top && top.score >= 3) ? top.resolver : 'fact_search';

    // "What about Tuesday?" carries no topic of its own — it means whatever
    // the last question meant. Borrow only when this question showed no
    // intent at all: "what time?" names its own topic and should give the
    // times for the day we were discussing, not repeat the whole answer.
    if (followUp && previous && previous.resolver && !this.namesOwnTopic(norm)) {
      if (!top || top.score < 3) resolver = previous.resolver;
    }

    // Asking what the rules ARE is a different question from asking what
    // today is. "What is the snow day policy" was being answered "yes, school
    // is open today" — it matched on "school" and "snow" and had no date.
    if (!ctx.date &&
        /\b(policy|policies|procedure|protocol|rules? (for|about|on)|how does .{0,20}work)\b/.test(norm)) {
      resolver = 'fact_search';
    }

    // "Thanksgiving next year" is not the next thing on the calendar.
    const upNext = norm.replace(/(^|[^a-z])next (school )?(year|month|week|(?:mon|tues?|wed(?:nes)?|thu(?:rs?)?|fri|satur|sun)(?:day)?)(?![a-z])/g, '$1');
    if (ctx.break_ && !containsPhrase(upNext, 'next')) resolver = 'break_dates';
    else if (resolver === 'next_occurrence' && ctx.date && upNext !== norm && !containsPhrase(upNext, 'next')) resolver = !ctx.date.isRange ? (/\bwhat time\b|\bhow (early|late)\b|\bwhen (do|does|will|is|are)\b.*\b(out|start|begin|end|over|open|dismiss\w*|finish)\b/.test(norm) ? 'bell_times' : ctx.scheduleKind && ctx.scheduleKind !== 'closed' ? 'day_schedule' : 'school_status') : followUp ? resolver : 'day_schedule';
    else if ((containsPhrase(norm, 'next') || containsPhrase(norm, 'upcoming')) && ctx.scheduleKind && !ctx.date) {
      resolver = 'next_occurrence';
    }

    // Counting or enumerating is the list question, however it is worded.
    // Without this, "how many early dismissal days are in this school year"
    // landed on day_schedule, found no date and answered about today. The
    // word list in the rules will always miss a phrasing; this does not,
    // because it keys off the shape of the question, not its vocabulary.
    if (ONE_DAY_RESOLVERS.indexOf(resolver) >= 0 && !ctx.date) {
      if ((this.asksForAll(norm) || namedYear(norm, t) || namedSchoolYear(norm, t)) && (ctx.scheduleKind || MULTI_DAY_SUBJECT.test(norm))) {
        resolver = 'list_occurrences';
      } else if (this.asksForCount(norm)) {
        // Counting something that is not on the calendar - "how many schools
        // are in the district", "how many students go to edison high". Still
        // not a question about today, and school_status was answering it
        // "Saturday, November 21 is a Saturday, so there is no school."
        resolver = 'fact_search';
      }
    }

    // "What about Friday", "when is MLK Day": a day and nothing else is a
    // question about that day.
    // ("Next month" reads as "the next one", and "teachers convention" as a
    // question about teachers.)
    const dayOnly = resolver === 'fact_search' ? (!top || top.score < 3)
      : resolver === 'next_occurrence' ? !ctx.scheduleKind
      : resolver === 'staff_lookup' && ctx.date && ctx.date.holiday;
    if (dayOnly && ctx.date && !this.namesOwnTopic(rest) && !(followUp && previous && previous.resolver)) {
      resolver = ctx.date.isRange ? 'calendar_list' : 'school_status';
    }

    // Questions told apart by their shape. See shapes in the rules.
    const shapes = this.rules.shapes || {};
    const bare = norm.replace(/'/g, '');
    const quiet = ['fact_search', 'school_status', 'calendar_list', 'bell_times', 'day_schedule', 'list_occurrences'];
    ctx.subject = this.eventSubject(norm);
    ctx.eventWords = this.eventWords(date ? rest : norm);
    if (resolver !== 'break_dates' && (shapes.backToSchool || []).some((p) => matches(bare, p))) {
      resolver = 'back_to_school';
    } else if (shapes.schoolList && matches(bare, shapes.schoolList) && (this.pack.schools || []).length) {
      resolver = 'school_list';
    } else if (ctx.subject && !ctx.break_ && resolver !== 'contact_info' && resolver !== 'staff_lookup' &&
               (ctx.date || /\b(when|next|upcoming|time|day|date)\b/.test(norm))) {
      resolver = 'next_event';
    } else if (/\b(next|upcoming)\b/.test(norm) && !ctx.date && !ctx.scheduleKind && !ctx.break_ &&
               quiet.concat('next_occurrence').indexOf(resolver) >= 0) {
      // "The next spirit week" is never a question about school today.
      if (ctx.eventWords.length) {
        if (/\b(when|what (day|date|time))\b|^(is there|the next|next|upcoming)\b(?! steps?\b)/.test(norm)) resolver = 'next_event';
        else if (resolver !== 'calendar_list') resolver = 'fact_search';
      } else if (/\bevents?\b/.test(norm)) resolver = 'calendar_list';
    } else if (!ctx.scheduleKind && !ctx.break_ && shapes.notHours && matches(bare, shapes.notHours) &&
               (resolver === 'bell_times' || (resolver === 'break_dates' && /\bwhat time\b/.test(norm)))) {
      resolver = resolver === 'bell_times' ? 'next_event' : 'fact_search';
    } else if (/\b(first|last) day of (school|classes|the school year)\b|\bwhen (does|do|will) (school|classes) (start|begin|open)\b.*\b(august|september|next (school )?year)\b/.test(norm)) {
      resolver = 'break_dates';
    } else if (resolver === 'day_schedule' && !ctx.date && ctx.scheduleKind && /\b(schedule|hours|times)\b/.test(norm)) {
      resolver = 'bell_times';
    }

    // A question that names a member of staff is about that person, whatever
    // else it is worded like. "What is Maria Ramsey's email" reaches here as
    // fact_search, because no word list can hold every name in a district;
    // the roster can, so it is asked. Only the two buckets that mean "no
    // better idea" are overridden - a question that already resolved to the
    // calendar or the bell times keeps its answer.
    // "Do we have Monday off", "is Monday a holiday"
    if (resolver === 'fact_search' && ctx.date && !ctx.date.holiday && /\boff\b|\bholiday\b|\bhave (any )?(school|classes)\b/.test(norm)) resolver = 'school_status';
    // "Is there a delay today", "any closings", "did they cancel school"
    if (['fact_search', 'school_status', 'day_schedule', 'calendar_list'].indexOf(resolver) >= 0 && !(ctx.date && ctx.date.isRange) &&
        /\b(delays?|delayed|closings?|closures?|(cancel|cancelled|canceled|call off|called off|calling off) (school|class|classes)|(school|classes) (\w+ )?(cancelled|canceled|called off))\b/.test(norm) &&
        !/\b(how|why|who|where|when|what|list|next|last|policy|policies|procedures?|notif\w*|find out|number|hotline|text|alerts?|times?|hours|roads?|streets?|bus|buses|library|office|offices|permanent\w*|disabilit\w*|speech|development\w*|learning|ever|usually|many)\b/.test(norm)) {
      const late = /\bdelay/.test(norm);
      if (late) ctx.scheduleKind = 'delayed_opening';
      resolver = late ? 'day_schedule' : 'school_status';
    }
    if (resolver === 'day_schedule' && !ctx.date && /\bwhat happens\b|\bwhat time\b|^when (?:do|does)\b/.test(norm)) resolver = 'bell_times';
    if (/\blast (?:school |full )?day\b.*\b(?:before|until)\b/.test(norm)) resolver = 'break_dates';
    else if (/^(?:what|which) day (?:does|do|will|is) (?:the )?(?:school|classes|school year)(?: year)? (?:end|over|let out|get out|finish)/.test(norm)) { ctx.break_ = 'summer break'; resolver = 'break_dates'; }
    // "Is the day before Thanksgiving a half day" is about that day.
    else if (resolver === 'break_dates' && ctx.date && !ctx.date.isRange && /^day (?:before|after) /.test(ctx.date.phrase) && !/^when\b/.test(norm)) resolver = ctx.scheduleKind && ctx.scheduleKind !== 'closed' ? 'day_schedule' : /\bwhat time\b/.test(norm) ? 'bell_times' : 'school_status';
    if (['school_status', 'day_schedule', 'fact_search'].indexOf(resolver) >= 0 && !ctx.date && /\b(?:during|in|over) (?:the )?summer\b/.test(norm) && /\bschool\b/.test(norm) && /^(?:is|do|does|are|will)\b/.test(norm)) { ctx.break_ = 'summer break'; resolver = 'break_dates'; }
    if (resolver === 'fact_search' && ctx.date && ctx.date.holiday && /\boff\b|\bholiday\b/.test(norm)) resolver = 'school_status';
    if (resolver === 'fact_search' && ctx.date && ctx.date.isRange && /\bfull week\b/.test(norm)) resolver = 'school_status';
    // "When does JPS get out", "what time is early release today"
    let plainly = false;
    if (shapes.dayTimes && matches(bare, shapes.dayTimes) && !matches(bare, shapes.notDayTimes) && !matches(bare, shapes.notHours) && !ctx.break_ && !ctx.subject &&
        (school || level || /\b(schools?|kids?|son|daughter|child|children|students?|they|he|she|classes|elementary|early (release|dismissal))\b/.test(norm)) &&
        !(ctx.date && ctx.date.isRange)) {
      resolver = 'bell_times'; plainly = true;
    } else if (['fact_search', 'school_status', 'day_schedule'].indexOf(resolver) >= 0 && /^(is|will) there\b.{0,20}\bearly (release|dismissal)\b/.test(norm)) {
      resolver = 'day_schedule'; plainly = true;
    }
    // "What time does preschool start": the schools that are one.
    if (/\b(pre-?k|pre school|preschool)\b/.test(norm) && resolver === 'bell_times') {
      const is = (s) => /\b(preschool|early (learning|childhood))\b/i.test(s.name);
      const own = (this.pack.schools || []).filter(is);
      if (own.length && !(ctx.school && is(ctx.school))) { ctx.school = null; ctx.levels = own.map((s) => s.level); }
    }
    // "Do I need to send my kid on Monday"
    if (/^(?:do|does|should|can|am) i (?:(?:need|have|supposed) to |still )*(?:send|bring|take|drop off) (?:my |the |our )?(?:kids?|child|children|son|daughter)(?: (?:in|to school|off))*(?: (?:on|for|this|next|today|tomorrow|(?:mon|tues|wednes|thurs|fri)day))*$/.test(norm)) { resolver = 'school_status'; plainly = true; }
    if (/\bnext (school day|day of (school|classes)|long weekend)\b|\bwhen is school next\b/.test(norm)) resolver = 'next_occurrence';
    if ((resolver === 'fact_search' || resolver === 'contact_info') &&
        this.staffNamesSomeone(norm, ctx.school)) {
      resolver = 'staff_lookup';
    }

    // What parents ask and the collection misses. A follow-up that names no
    // topic keeps the last one: "late bus?" then "what about JPS?".
    const said = previous && String(previous.resolver || '');
    const keep = said && said.indexOf(PARENT_ANSWER) === 0 && followUp && !this.namesOwnTopic(norm)
      ? said.slice(PARENT_ANSWER.length) : '';
    const parent = plainly || this.staffNamesSomeone(norm, ctx.school) ? null : this.pickParentAnswer(ctx, keep);
    if (parent) resolver = PARENT_ANSWER + parent.topic.id;
    else if (resolver.indexOf(PARENT_ANSWER) === 0) resolver = 'fact_search';

    const fn = {
      school_status: this.rSchoolStatus, day_schedule: this.rDaySchedule,
      bell_times: this.rBellTimes, next_occurrence: this.rNextOccurrence,
      break_dates: this.rBreakDates, calendar_list: this.rCalendarList,
      list_occurrences: this.rListOccurrences,
      absence_report: this.rAbsence, contact_info: this.rContact,
      staff_lookup: this.rStaffLookup, announcements: this.rAnnouncements,
      back_to_school: this.rBackToSchool, school_list: this.rSchoolList, next_event: this.rNextEvent
    }[resolver] || this.rFactSearch;

    const out = this.withBlindNote(parent ? this.rParentAnswer(ctx, parent) : fn.call(this, ctx), ctx);
    out.debug = {
      resolver: resolver,
      topIntent: top ? top.id : '',
      topScore: top ? top.score : 0,
      dateSlot: ctx.date ? `${isoOf(ctx.date.start)}..${isoOf(ctx.date.end)} (${ctx.date.phrase})` : '',
      // ctx.school, not the local `school`: a follow-up can adopt the school
      // from the previous question after that local was set.
      schoolSlot: ctx.school ? ctx.school.id : '',
      levelSlot: ctx.level || '',
      scheduleSlot: ctx.scheduleKind || '',
      breakSlot: ctx.break_ || '',
      followUp: followUp
    };
    // Pass this back in as `previous` on the next question.
    out.context = {
      resolver: resolver,
      dateStart: ctx.date ? isoOf(ctx.date.start) : '',
      dateEnd: ctx.date ? isoOf(ctx.date.end) : '',
      dateIsRange: ctx.date ? !!ctx.date.isRange : false,
      datePhrase: ctx.date ? ctx.date.phrase : '',
      schoolId: ctx.school ? ctx.school.id : '',
      named: ctx.named === undefined ? !!this.resolveSchool(date && date.holiday ? rest : norm) : ctx.named
    };
    return out;
  };

  // ================================================================ alerts

  /** @param pack  whose posts these are: a school named in one, or another district, is told apart by it */
  function AlertParser(rules, timeZone, pack) {
    this.rules = rules || {};
    this.tz = timeZone || 'America/New_York';
    this.names = namesIn(pack);
    this.engine = new AnswerEngine({ district: { timeZone: this.tz } }, rules);
    this.compiled = Object.create(null);
  }

  const COMMON_NAME = /^(the|of|at|and|school|schools|district|public|township|twp|city|county|town|borough|regional|community|central|unified|independent|consolidated|area|isd|cisd|usd|cusd|sd|high|middle|elementary|primary|intermediate|junior|senior|secondary|academy|preschool|early|learning|childhood|center|campus|charter|magnet|north|south|east|west|new|day|alternative|success|online|virtual)$/;

  /**
   * The names to look for in a post: `ours` are the words of the district's
   * own name, and `schools` finds one of its schools.
   */
  function namesIn(pack) {
    const d = (pack && pack.district) || {}, words = (t) => plain(t).replace(/[^a-z0-9\u00c0-\u024f' ]+/g, ' ').split(' ').filter(Boolean);
    const ours = new Set(words(`${d.name || ''} ${d.shortName || ''}`));
    // "Township" is in our name, and in "Piscataway Township Schools".
    const own = new Set([...ours].filter((w) => !COMMON_NAME.test(w)));
    const found = new Set(), bySchool = Object.create(null), levels = Object.create(null);
    for (const s of ((pack && pack.schools) || [])) {
      const mine = bySchool[s.id] = [];
      if (/^(?:elementary|middle|high)$/.test(s.level || '')) levels[s.id] = s.level;
      for (const n of [s.name, s.shortName].concat(s.aliases || [])) {
        const all = words(n), full = all.join(' ').replace(/ schools?$/, '');
        if (full.length > 2) mine.push(full);
        while (all.length && (all[all.length - 1] === 'jr' || COMMON_NAME.test(all[all.length - 1]))) all.pop();
        const own = all.filter((w) => !COMMON_NAME.test(w) && !ours.has(w));
        if (own.length && all.join(' ').length > 2 && !/^\d+$/.test(all.join(''))) { found.add(all.join(' ')); mine.push(all.join(' ')); }
      }
    }
    const alt = [...found].sort((a, b) => b.length - a.length || (a < b ? -1 : 1)).map(escapeRe).join('|');
    return { ours: own.size ? own : ours, any: ours.size > 0, bySchool: bySchool, levels: levels, schools: alt ? new RegExp(`(?:^|[^a-z0-9'])(?:${alt})(?![a-z0-9]|'s|s'| (?:and \\w+'s|jr|day|birthday|holiday|ave|avenue|street|st|road|rd|drive|lane|highway|boulevard|blvd|turnpike|pike|county|library|hospital)(?![a-z]))`) : null };
  }

  /** Lower case, straight quotes, single spaces: what the patterns expect. */
  function plain(s) {
    return String(s || '').toLowerCase().replace(/[\u2018\u2019\u02bc]/g, "'")
      .replace(/\b([ap])\.\s?m\b\.?/g, '$1m').replace(/\s+/g, ' ').trim();
  }

  /** "Jan. 26", "Mr. Lee" and "5 p.m." do not end a sentence. */
  function sentencesOf(line) {
    return String(line)
      .replace(/\b([js]r)\.(?=\s+(?:elementary|middle|high|school|day|memorial|birthday|holiday)\b)/gi, '$1')
      .replace(/\b(mr|mrs|ms|dr|st|vs|jan|feb|mar|apr|jun|jul|aug|sept|sep|oct|nov|dec|mon|tues|tue|wed|thurs|thu|fri|hrs?|a\.m|p\.m)\.(?=\s)/gi, '$1')
      .replace(/\b([A-Z])\.(?=\s+[A-Z][a-z])/g, '$1')       // "J.P. Stevens"
      .replace(/\?+(?=\s|$)/g, '?.')
      .split(/[.!;\u2022]+(?:\s+|$)/).map((s) => s.trim()).filter(Boolean);
  }

  /**
   * "Schools will close at 1 p.m. today" is an early dismissal, and "buildings
   * will be closed by 4 p.m." is after school. Neither is a day off.
   */
  AlertParser.prototype.closingHours = function (low) {
    return low.replace(/\bearly\s+clos(?:ing|ure)\b(?!\s+(?:procedur|polic|plan))/g, 'early dismissal')
      .replace(/\bclos(?:e|es|ed|ing)\s+((?:(?:for|the|day|today|tomorrow|this|afternoon|early|on|mon(?:day)?|tues?(?:day)?|wed(?:nesday)?|thu(?:rs(?:day)?)?|fri(?:day)?|january|february|march|april|may|june|september|october|november|december|\d{1,2}(?:st|nd|rd|th)?)\b,?\s+)*)(?:(?:beginning|starting|effective)\s+)?(?:at|by|after|as\s+of|beginning|starting)\s+(noon|\d{1,2})(?::(\d\d))?(?!\d|\/|st\b|nd\b|rd\b|th\b)(?:\s*(am|pm|o'clock)\b)?/g, (all, words, hour, min, half, at) => {
        let h = hour === 'noon' ? 12 : +hour;
        if (half === 'pm' && h < 12) h += 12;
        else if (half !== 'am' && h < 8) h += 12;
        if (h < 10 || h > 23) return all;                   // "closed as of 6 a.m."
        if (!this.closesSchool(low.slice(0, at))) return `thing ${words}`;
        if (h >= 15 || (/\boffices?\b[^.;,]{0,20}$/.test(low.slice(0, at)) && !/\b(?:schools|classes|students|buildings)\b|\bschool\b(?!\s+offices?)/.test(low.slice(0, at))) || (low.indexOf('thing') >= 0 && this.isThings(low, at, at + all.length))) return `thing ${words}`;
        return `early dismissal ${words}at ${hour}${min ? ':' + min : ''}${half === 'pm' || half === 'am' ? ' ' + half : ''}`;
      });
  };

  /**
   * Whether what "closes tomorrow at noon" is school: "All schools will", "we
   * are", nothing at all. "The PTO raffle closes" and "the form will close"
   * are about something else.
   */
  AlertParser.prototype.closesSchool = function (head) {
    const part = head.split(/[,:;]\s|\b(?:and|but|so|that|because)\s/).pop();
    const words = part.replace(/[^a-z' ]+/g, ' ').split(' ').filter((w) => w && !/^(?:will|be|is|are|was|also|now|both|all|on|to|today|tomorrow|this|next|(?:mon|tues|wednes|thurs|fri)day|(?:mon|tue|tues|wed|thu|thur|thurs|fri)|jan\w*|feb\w*|mar|march|apr\w*|may|june?|sept?\w*|oct\w*|nov\w*|dec\w*|reminder|update|early|then|please|note|st|nd|rd|th)$/.test(w));
    if (!words.length || /\b(?:schools|districts?|we|classes|students)\b/.test(part)) return true;
    return /^(?:school|buildings?|campus(?:es)?|offices?|everyone|elementary|middle|high|preschools?|academy|isd)$/.test(words[words.length - 1]) ||
      (!!this.names.schools && this.names.schools.test(` ${words.slice(-4).join(' ')}`));
  };

  /** One pattern from the rules with its <parts> filled in, compiled once. */
  AlertParser.prototype.re = function (pattern) {
    if (!this.compiled[pattern]) {
      const parts = (this.rules.alerts && this.rules.alerts.parts) || {};
      const fill = (p) => p.replace(/<([a-zA-Z]+)>/g, (m, k) => (k in parts ? fill(parts[k]) : m));
      this.compiled[pattern] = new RegExp(fill(pattern), 'g');
    }
    this.compiled[pattern].lastIndex = 0;
    return this.compiled[pattern];
  };

  AlertParser.prototype.found = function (text, pattern) {
    return !!pattern && this.re(pattern).test(text);
  };

  AlertParser.prototype.foundAny = function (text, patterns) {
    return (patterns || []).some((p) => this.found(text, p));
  };

  AlertParser.prototype.swap = function (text, patterns, to) {
    return (patterns || []).reduce((t, p) => t.replace(this.re(p), to), text)
      .replace(/\s+/g, ' ').trim();
  };

  // How far ahead a day school is on may be announced, and so how old a post may be.
  const OPEN_LEAD_DAYS = 200;

  // What an earlier post was about, going by the words that take it back.
  const newsOf = (text) => (/dismiss|releas|session|half|early/.test(text) ? 'early_dismissal' : /delay|late/.test(text) ? 'delayed_opening' : /clos|cancel/.test(text) ? 'closed' : undefined);

  const SCHOOL_WORD = /\b(schools?|districts?|classes)\b/;
  // Delays that can only be a school's, whatever else the sentence mentions.
  const SCHOOL_DELAY = /\b(opening|start|arrival|session|dismissal|release|out|day)\b/;

  /**
   * What one sentence says about whether there is school.
   *
   * Returns [{ kind, days, undo }]. An empty `days` means it announces a
   * closing without saying which day. The rules file explains the steps, and
   * their order is the point: whatever is not a closing is taken out first,
   * so what is left can be believed.
   */
  AlertParser.prototype.readSentence = function (sentence, postedAt, schoolId) {
    const cfg = this.rules.alerts;
    let low = plain(sentence);
    if (/\?$/.test(low)) return [];            // "Will school be closed tomorrow?"
    if ((cfg.reject || []).some((r) => low.indexOf(String(r)) >= 0)) return [];

    const said = [];
    low = this.swap(low, cfg.strip, ' ');

    // "The concert will be on Thursday, February 11 due to the recent closing"
    if (cfg.reason) {
      low = low.replace(this.re(cfg.reason), (why, at) => {
        const runs = this.dayRuns(why, postedAt).concat(this.dayRuns(low.slice(at + why.length, at + why.length + 12), postedAt).filter((r) => r.at < 2));
        const soon = runs.length || /\btomorrow's\b/.test(why) ? /\btomorrow's\b/.test(why) || runs.some((r) => r.days.some((d) => d >= postedAt)) : /\b(?:today|tomorrow|tonight|this (?:morning|afternoon|evening))\b/.test(low) &&
            !this.dayRuns(low, postedAt).some((r) => r.days.some((d) => dayDiff(postedAt, d) > 1));
        return soon ? why : ' ';
      }).replace(/\s+/g, ' ').trim();
    }

    // "Closed Wednesday, January 13, not tomorrow": tomorrow is taken back.
    const not = cfg.notDay ? this.re(cfg.notDay).exec(low) : null;
    if (not && (SCHOOL_WORD.test(low) || /\bwe\b/.test(low))) {
      const rest = low.slice(not.index + not[0].length), run = this.dayRuns(rest, postedAt)[0];
      if (run && run.at === 0 && !run.week) {
        said.push({ kind: 'check', days: run.days.slice(0, 1), undo: true });
        low = low.slice(0, not.index) + rest.replace(/^(?:\w+day|\w+)\b(?:,?\s+[a-z]+\s+\d{1,2})?/, ' ');
      }
    }

    // "We will use Presidents Day, February 15, as a make-up day."
    const asked = plain(sentence);
    const made = cfg.makeUp ? this.re(cfg.makeUp).exec(asked) : null;
    if (made) {
      // "Due to today's closing, March 29 will now be a school day": the day
      // it is said of, and not the one that is the reason. "Schools will be
      // closed on February 2, and March 29 will now be a school day" is two
      // pieces of news.
      const lead = cfg.leadIn ? this.re(cfg.leadIn).exec(asked) : null;
      let from = lead && lead[0].length <= made.index ? lead[0].length : 0;
      const head = asked.slice(from, made.index), shut = /\b(?:clos(?:ed|ing|e)|no school)\b/.exec(head);
      const join = shut ? head.lastIndexOf(' and ') : -1;
      if (shut && join > shut.index) {
        said.push(...this.readSentence(head.slice(0, join), postedAt, schoolId));
        from += join + 5;
      }
      const near = this.dayRuns(asked.slice(from), postedAt), end = made.index + made[0].length - from;
      const run = near.filter((r) => r.at < end).pop() || near[0];
      if (run) return said.concat({ kind: 'open', days: run.days, undo: true, extra: true });
    }
    // "The make-up day for this closure will be Monday, March 29."
    const madeUp = cfg.makeUpOn && !this.found(asked, cfg.maybe) ? this.re(cfg.makeUpOn).exec(asked) : null;
    if (madeUp) {
      const run = this.dayRuns(asked.slice(madeUp.index + madeUp[0].length), postedAt)[0];
      if (run && !run.week) said.push({ kind: 'open', days: run.days, undo: true, extra: true });
      const cut = this.re(cfg.makeUpOn).exec(low);
      if (cut) low = low.slice(0, cut.index);
    }

    let reopens = null;
    const back = cfg.resumes ? this.re(cfg.resumes).exec(low) : null;
    if (back) {
      const runs = this.dayRuns(low.slice(back.index), postedAt);
      if (runs.length && !/\boffices?\b[^.;]{0,12}$/.test(low.slice(0, back.index)) && (SCHOOL_WORD.test(low) || (/\bwe\b/.test(low) && this.swap(low, cfg.things, ' thing ').indexOf('thing') < 0))) {
        reopens = runs[0].days[0];
        said.push({ kind: 'open', days: runs[0].days, undo: true,
          again: this.swap(low, cfg.things, ' thing ').indexOf('thing') < 0 && (!!schoolId || !(this.found(asked, cfg.someSchools) || this.namesOne(sentence, asked) || this.namesOther(sentence))) });
      }
      low = low.slice(0, back.index);
    }

    low = this.swap(low, cfg.things, ' thing ');
    low = this.closingHours(this.swap(low, [cfg.thingAt], ' thing '));
    const aboutThing = low.indexOf('thing') >= 0;
    // "The game cancelled because of the school closing will be played
    // Wednesday": the day is the game's.
    if (cfg.moved && aboutThing && this.found(low, cfg.moved)) return said;

    // On the district's own feed, a closing that names one school or one
    // level is not everybody's, and there is no telling whose parent is
    // reading.
    const level = !schoolId && (this.found(low, cfg.someSchools) || this.found(asked, cfg.someSchools));
    const everyone = this.found(low, cfg.everyone);
    const single = schoolId ? this.namesElse(sentence, asked, schoolId) : ((!/\b(schools|districts?)\b/.test(low) &&
                   ((level && /\bschool\b/.test(low)) || this.found(sentence, cfg.oneSchool))) ||
                   (!everyone && this.namesOne(sentence, asked)));
    const maybe = this.found(low, cfg.maybe) || /\bin the event (?:of|that)\b/.test(asked) || (!schoolId && this.namesOther(sentence));

    let hits = [];
    const look = (kind, patterns, undo) => {
      for (const p of patterns || []) {
        const re = this.re(p);
        let m;
        while ((m = re.exec(low)) !== null) {
          const at = m.index, end = at + m[0].length;
          if (end === at) { re.lastIndex++; continue; }
          if (hits.some((h) => at < h.end && h.at < end)) continue;
          // "Bus 12 is on a two-hour delay": the delay is the bus's. "We will
          // be on a two-hour delay so that the lots can be cleared" is not.
          if (aboutThing && kind !== 'closed' && !SCHOOL_WORD.test(low) && !/\bstudents\b/.test(m[0]) && !(kind !== 'check' && SCHOOL_DELAY.test(m[0])) && this.isThings(low, at, end)) continue;
          // "The high school guidance office will be closed Friday"
          if (kind === 'check' && !undo && /\bthing\s+(?:(?:will|is|are|be|also|now|remain)\s+)*clos(?:ed|ing)$/.test(low.slice(0, end)) && !/\b(?:schools|classes|districts?(?!')|buildings|and|all)\b/.test(low.slice(0, end))) continue;
          // "The game scheduled for tomorrow has been cancelled", "Coffee with
          // the Principal is cancelled".
          if (kind === 'check' && !undo && /^(?:cancel+ed|called\s+off)$/.test(m[0]) && !/\b(?:schools|classes|students|districts?|buildings|sessions?|everything|all|school\s+day)\b/.test(low) &&
              (!SCHOOL_WORD.test(low) || /\bthing\b/.test(low.slice(0, at)))) continue;
          // "Tomorrow is a virtual day, not a snow day": not a normal one.
          hits.push({ kind: undo && kind === 'open' && patterns === cfg.notClosed && /^(?!.*\bnot\s+(?:be\s+)?(?:an?\s+)?(?:virtual|remote)\b).*\b(?:virtual|remote|e-?learning|online|cyber|asynchronous)\b[^.;]{0,25}?\bday\b/.test(low) ? 'check' : kind, at: at, end: end, text: m[0], undo: undo });
        }
      }
    };
    look('open', cfg.notClosed, true);
    look('check', cfg.calledOff, true);
    look('closed', cfg.kinds.closed, false);
    look('delayed_opening', cfg.kinds.delayed_opening, false);
    look('early_dismissal', cfg.kinds.early_dismissal, false);
    // "Early dismissal today and closed tomorrow"
    if (hits.some((h) => !h.undo) && !hits.some((h) => h.kind === 'closed')) look('closed', [cfg.alsoClosed || '$^'], false);
    // "Open tomorrow and closed Wednesday". When both are said of one day, or
    // no telling of which, neither is to be believed.
    let mixed = hits.some((h) => h.kind === 'closed' && !h.undo);
    if (mixed || !hits.length) {
      const before = hits.length;
      look('open', cfg.open, true);
      // "Open from 11 to 1 for meal pickup" is not school.
      hits = hits.filter((h, i) => i < before || !this.found(low.slice(h.end), cfg.openFor));
      // "School will be in session virtually tomorrow"
      if (!mixed && hits.length && this.found(low, cfg.remoteWord)) hits.forEach((h) => { h.kind = 'check'; h.undo = false; });
      if (!mixed && hits.length) look('closed', [cfg.alsoClosed || '$^'], false);
      mixed = hits.some((h, i) => i >= before && h.kind === 'open') && hits.some((h) => h.kind === 'closed' && !h.undo);
    }
    if (!hits.length) look('check', cfg.kinds.check, false);

    // "The delay has been turned into an all-remote day": a delay and a
    // closing in one breath, and no telling which of them stands.
    const torn = !hits.some((h) => h.kind === 'closed') && hits.some((h) => h.kind === 'delayed_opening' || h.kind === 'early_dismissal') &&
      this.found(hits.reduce((t, h) => t.replace(h.text, ' '), low).replace(/\bthing\b[^.;,]*|\bnot\b[^.;,]{0,12}\bclos\w+/g, ' '), cfg.closingWord);

    // "Not closed, but on a two-hour delay" is a delay.
    if (hits.some((h) => !h.undo) && !mixed) hits = hits.filter((h) => !h.undo);
    hits.sort((a, b) => a.at - b.at);
    if (mixed) {
      const days = hits.map((h, i) => this.daysNear(low.slice(i ? hits[i - 1].end : 0, h.end), low.slice(h.end, i + 1 < hits.length ? hits[i + 1].at : low.length), postedAt).days.map(isoOf));
      const on = [].concat(...days.filter((d, i) => hits[i].kind === 'open')), off = [].concat(...days.filter((d, i) => hits[i].kind === 'closed'));
      if (days.some((d, i) => !d.length && hits[i].kind === 'open') || on.some((d) => off.indexOf(d) >= 0)) {
        hits = hits.filter((h) => h.kind !== 'open');
        hits.forEach((h) => { if (h.kind === 'closed') h.kind = 'check'; });
        mixed = 'both';
      }
    }

    const used = [];
    hits.forEach((h, i) => {
      const next = i + 1 < hits.length ? hits[i + 1].at : low.length;
      // "Wednesday is an early dismissal and Thursday is a single session"
      const front = low.slice(i ? hits[i - 1].end : 0, h.end);
      let after = low.slice(h.end, next);
      if (i + 1 < hits.length && /^,?\s*and\b/.test(after) && this.dayRuns(front, postedAt).length && this.dayRuns(after.replace(/^,?\s*and\s+(?:on\s+)?/, ''), postedAt).some((r) => r.at === 0)) after = '';
      const near = this.daysNear(front, after, postedAt);
      used.push(...near.days.map(isoOf));
      const part = level && !everyone;
      const unsure = maybe || single || part || torn;
      // "Schools are open tomorrow, except Lincoln": somebody's is not.
      const but = h.kind === 'open' && /\b(?:except(?:ion)?|other than)\b/.test(low);
      if (h.kind === 'open' && !but && (unsure || near.until)) return;
      if (h.undo && near.week) return;
      let kind = (unsure || near.until) ? 'check' : h.kind, days = near.days;
      // "Closed until further notice"
      if (!h.undo && /^(closed|check)$/.test(h.kind) && cfg.untilNotice && !aboutThing && this.found(low, cfg.untilNotice) && /\b(clos\w+|cancel\w*|no (school|classes))\b/.test(h.text)) {
        const from = days.length ? addDays(days[days.length - 1], 1) : postedAt, more = [];
        for (let d = from; dayDiff(postedAt, d) <= 14; d = addDays(d, 1)) if (weekday(d) % 6) more.push(d);
        said.push({ kind: 'check', days: more, undo: false, ongoing: true });
        used.push(...more.map(isoOf));
        if (!days.length) return;
      }
      // "Closed Tuesday and will reopen Thursday": Wednesday too.
      if (h.kind === 'closed' && reopens && days.length) {
        for (let d = addDays(days[days.length - 1], 1); d < reopens && days.length < 15; d = addDays(d, 1)) days = days.concat(d);
      }
      if (near.weekday && kind !== 'open') {
        // "Closed Monday", posted on a Monday.
        const day = days[0];
        if (this.found(low, cfg.nextDay)) days = [addDays(day, 7)].concat(days.slice(1));
        else if (!this.found(low, cfg.thisDay)) { kind = 'check'; days = days.concat(addDays(day, 7)); }
      }
      // "12-month employees report on a two-hour delay."
      if (!days.length && (h.kind === 'delayed_opening' || h.kind === 'early_dismissal') && !SCHOOL_WORD.test(low) && !/\bstudents\b/.test(low) &&
          /\b(staff|employees|personnel|custod\w+|administrators?|offices?)\b/.test(low)) return;
      // "In the event of a two-hour delay, elementary schools begin at 10:55."
      if (!days.length && /^\W*(?:please\s+note\W+|reminder\W+)?on\s+(?:(?:any|all|a|the)\s+)?(?:[\w-]+\s+){0,2}?(?:delay\w*|late|early|half|single|snow)\b[^.;,]{0,25}?\bdays?\b/.test(low)) return;
      if (!days.length && maybe && /^(?:[^:]{0,40}:\s*|(?:just\s+)?(?:an?\s+)?(?:\w+\s+)?reminder(?:\s+that)?\s+|please\s+(?:note|remember)\s+(?:that\s+)?)?(?:if|in the (?:event|thing)|in case|when|whenever|should)\b/.test(low)) return;
      // "The two-hour delay has been cancelled", and no day in it.
      if (!days.length && h.undo && h.kind === 'check') {
        said.push({ kind: 'check', days: [], undo: true, back: true, about: newsOf(h.text) });
        return;
      }
      if (!days.length && h.kind !== 'open' && mixed !== 'both' &&
          (h.undo || low.length > (h.kind === 'closed' ? 220 : 160) || (h.kind === 'check' ? unsure || !this.found(low, cfg.undatedCheck)
            : (kind === 'check' && !part && !single) || !(this.found(h.text, cfg.undated) || this.found(low, cfg.undatedIf || '$^'))))) return;
      const one = { kind: kind, days: days, undo: h.undo && !but, like: h.kind };
      // What it would have been, if it were about everybody.
      if (part && !maybe && !single && !torn && kind === 'check' && !h.undo && h.kind !== 'check') one.about = h.kind;
      // "The two-hour delay has been cancelled and schools will open on time
      // today."
      if (kind === 'check' && h.kind === 'check' && one.undo && !unsure && newsOf(h.text) && !/moved|changed|postponed|rescheduled/.test(h.text) && this.foundAny(low.slice(h.end), cfg.open)) { one.kind = 'open'; one.about = newsOf(h.text); }
      // "Schools will dismiss at their regular times today" takes back an
      // early dismissal, and not this morning's delay.
      if (kind === 'open' && /\b(?:dismiss|releas|let\s+out|end)/.test(h.text)) one.about = 'early_dismissal';
      else if (kind === 'open' && /\b(?:on\s+time|on-time|no\s+delay|(?:opening|start|arrival)$)/.test(h.text)) one.about = 'delayed_opening';
      said.push(one);
    });

    // "The single session on February 11 has been moved to February 25":
    // neither day is what the calendar says.
    if (hits.some((h) => h.undo && h.kind === 'check' && /\b(?:rescheduled|postponed|moved|changed)\b/.test(h.text))) {
      const both = [];
      for (const run of this.dayRuns(low, postedAt)) {
        if (!run.week) both.push(...run.days.filter((d) => d >= postedAt && used.indexOf(isoOf(d)) < 0));
      }
      if (both.length) said.push({ kind: 'check', days: both, undo: true });
    }

    // Words of a closing or a day off, a day, and nothing here that could read
    // the two together: a parent should see it, and not "open".
    if (!said.some((x) => x.kind !== 'open') && !hits.length && cfg.hint && low.length <= 300) {
      const m = this.re(cfg.hint).exec(low);
      const days = m ? this.daysNear(low.slice(0, m.index + m[0].length), low.slice(m.index + m[0].length), postedAt).days.filter((d) => d >= postedAt && dayDiff(postedAt, d) <= 21) : [];
      // "All classes and activities are suspended", "classes will not meet"
      const plainly = !!m && /^(?:schools?|classes)\b.*\b(?:suspended|not\s+(?:thing|operate))$/.test(m[0]);
      if (days.length && (plainly || (!(aboutThing && !/\bstudents\b/.test(m[0]) && this.isThings(low, m.index, m.index + m[0].length)) && !/\bthing\b/.test(m[0]))) && !this.found(low, cfg.openFor)) said.push({ kind: 'check', days: days, undo: false, net: true });
    }

    // A day named in the same breath as a closing, and joined to it in some
    // way this did not follow. Not one to call open.
    if (hits.some((h) => h.kind === 'closed' && !h.undo)) {
      let from = hits.find((h) => h.kind === 'closed' && !h.undo).end;
      const rest = [];
      for (const run of this.dayRuns(low, postedAt)) {
        if (run.at < from) continue;
        const gap = low.slice(from, run.at);
        from = run.at;
        if (/^[a-z]+('s| (night|evening))\b/.test(low.slice(run.at)) || /\b(thing|mov\w+|reschedul\w+|postpon\w+|updates?|held|until|deadline|original\w*|announc\w+|meet\w*)\b/.test(gap)) continue;
        for (const d of run.days.concat(run.more || [])) if (d > postedAt && weekday(d) % 6 && used.indexOf(isoOf(d)) < 0) rest.push(d);
      }
      if (rest.length) said.push({ kind: 'check', days: rest, undo: false });
    }
    return said;
  };

  /** "Edison Schools / CLOSED / Tuesday, January 12", in three lines, is one sentence. */
  function joinClosed(text) {
    return text.replace(/([^\n.!?]*[a-z][^\n.!?]*)\n\s*((?:(?:will be|are|is)\s+)?closed)(?=\W*(?:\n|$))/gi, '$1 $2')
      // "Status: CLOSED / Date: Tuesday, January 12"
      .replace(/\bstatus:[ \t]*([^\n:]*\b(?:clos|delay|dismiss|early|late)[^\n:]*)\n\s*date:[ \t]*/gi, 'Schools $1 ')
      .replace(/\bdate:[ \t]*([^\n]*\d)[ \t]*\n\s*status:[ \t]*(?=[^\n]*\b(?:clos|delay|dismiss|early|late))/gi, '$1: Schools ')
      // "DELAYED OPENING / Tuesday, February 2", at the top of a post.
      .replace(/^((?:[^\n]{0,60}\n\s*)?[^\n\d]{0,20}\b(?:delayed\s+opening|late\s+start|hour\s+delay|early\s+dismissal)[\s!:]*)\n\s*((?:(?:mon|tues|wednes|thurs|fri)day,?\s+)?(?:january|february|march|april|may|june|september|october|november|december)\s+\d{1,2}(?:,\s*\d{4})?\s*(?:\n|$))/i,
        (all, head, day) => (/\b(?:january|february|march|april|may|june|september|october|november|december)\s+\d/i.test(head) ? all : `${head} ${day}`))
      // "February 15 was scheduled as a holiday. It will now be a school day."
      .replace(/\b((?:was|were|had been)\s[^\n.!?]{0,60}?\b(?:holiday|day off|break))[.!]\s+(?:it|this|(?:that|this) day)(?=\s+(?:will|is)\s[^\n.!?]{0,40}?\bschool day\b)/gi, '$1 and')
      // Not in a list of dates, where the next line has news of its own.
      .replace(/([^\n]*\bclosed)[\s:-]*\n\s*(?=(?:(?:today|tomorrow|on)\b|(?:mon|tues|wednes|thurs|fri)day\b|(?:january|february|march|april|may|june|september|october|november|december)\s+\d|\d{1,2}\/\d))/gi,
        (all, head) => (/\b(?:mon|tues|wednes|thurs|fri)day\b|\b(?:jan|feb|mar|apr|may|june?|sept?|oct|nov|dec)[a-z]*\.?\s+\d|\d\/\d/i.test(head) ? all : head + ' '));
  }

  /** Whether what was found is said of a thing, and not of school. */
  AlertParser.prototype.isThings = function (low, at, end) {
    const after = low.slice(end), people = /\b(?:we|students|everyone|children)\b/;
    if (/^[\s,]*(?:(?:on|for|in|with|to|of|all|any|the|our|some|no|both|at|\d+)\s+)*thing\b/.test(after) && !/^\s*,/.test(after)) return true;
    // The nearest part of the sentence in front of it that is more than a day
    // or a verb: "All things planned for tomorrow, January 12, are cancelled".
    const parts = low.slice(0, at).split(/[,:]\s|\b(?:and|but|so|because|while)\b/);
    while (parts.length) {
      const part = parts.pop();
      const at = part.lastIndexOf('thing');
      if (at >= 0) return !people.test(part.slice(at));
      const words = part.replace(/\b(?:are|is|was|will|be|been|being|has|have|had|also|now|all|both|to|on|for|the|this|next|today|tomorrow|tonight|(?:mon|tues|wednes|thurs|fri|satur|sun)day|january|february|march|april|may|june|september|october|november|december|a|an|two|one|three)\b|[^a-z]+/g, '');
      if (words) return false;
    }
    return false;
  };

  /**
   * Alerts in one live-feed post body. postedAt is an anchor date. schoolId is
   * set when the post came from one school's own feed.
   */
  AlertParser.prototype.fromStatus = function (status, postedAt, schoolId) {
    const cfg = this.rules.alerts;
    if (!cfg) return [];
    let text = joinClosed(htmlToText(status));
    if (!text) return [];
    // "After-school enrichment runs Tuesdays. There will be no classes on
    // January 19": the program's.
    const course = cfg.program ? this.re(cfg.program).exec(plain(text)) : null;
    if (course && !/\b(?:schools|districts?|snow|weather|emergency)\b|\bschool (?:is|will be) closed\b/.test(plain(text).replace(/\bafter-? ?schools?\b/g, ' '))) {
      // Only what comes after the program: "No classes tomorrow. Clubs are
      // cancelled too" is school.
      const first = text.search(/\bno class(?:es)?\b|\bclass(?:es)?\b[^.;]{0,40}?\b(?:cancel|not )/i);
      if (first > course.index) {
        text = text.replace(/\bno class(?:es)?\b/gi, 'no sessions').replace(/\bclass(?:es)?(?= (?:\w+ ){0,3}(?:cancel|not |resum))/gi, 'sessions');
      }
    }
    // A sheet of times for every kind of day.
    const sheet = cfg.sheet && this.found(plain(text), cfg.sheet) && !/\b(?:today|tomorrow|tonight|this morning|in effect|will (?:be )?(?:follow|on|operat)\w*|(?:are|is) (?:follow|operat)\w*)\b/.test(plain(text));
    const inReach = (d, most) => {
      const lead = dayDiff(postedAt, d);
      return lead >= -1 && lead <= (most || cfg.maxLeadDays || 7);
    };

    let out = [];
    let undated = '', undatedKind = '', undatedText = '', undatedAt = -1, at = -1, openSaid = false, openAbout, back = null;
    for (const raw of text.split('\n')) {
      const line = raw.trim();
      if (line.length < 8 && !/^\W*closed\W*$/i.test(line)) continue;
      for (const sentence of sentencesOf(line)) {
        at++;
        for (const r of this.readSentence(sentence, postedAt, schoolId)) {
          if (!r.days.length) {
            if (r.back) back = back || r;
            else if (r.kind === 'open') { openAbout = openSaid && openAbout !== r.about ? undefined : r.about; openSaid = true; }
            else if (sheet && (r.like || r.kind) !== 'closed') continue;
            else if (sheet && !/\b(?:are|is|will be|now)\b/.test(plain(sentence))) continue;
            else if (undated !== 'closed') { undated = r.kind; undatedKind = r.like || r.kind; undatedText = plain(sentence); undatedAt = at; }
          }
          for (const d of r.days) {
            if (inReach(d, r.kind === 'open' ? OPEN_LEAD_DAYS : 0)) out.push({ kind: r.kind, date: d, line: line, undo: r.undo, again: r.again, about: r.about, like: r.like, ongoing: r.ongoing, extra: r.extra, net: r.net, at: at, shut: /\bclos(ed|ing|ure)\b/.test(plain(sentence)) });
          }
        }
      }
    }

    // "SCHOOLS CLOSED", and no day anywhere near it. Use the one other day the
    // post names, or else today and tomorrow, and leave it to the parent.
    const whole = text.replace(/\s*\n\s*/g, ' '), short = whole.length > 300 ? whole.slice(0, 297) + '...' : whole;
    const say = (kind, d, undo) => out.push({ kind: kind, date: d, line: short, undo: !!undo });
    // "Good morning. All schools are on a two-hour delay due to icy roads."
    if (undated === 'delayed_opening' && !out.length && /^\W*(?:(?:edison|[a-z]+)\W+(?:township\W+)?(?:families|community|parents)\W+)?good\s+morning\b/i.test(whole)) say('delayed_opening', postedAt);
    else if (undated && !out.length) {
      const days = [], about = [];
      let k = -1;
      for (const line of text.split('\n')) {
        for (const sentence of line.trim().length < 8 && !/^\W*closed\W*$/i.test(line.trim()) ? [] : sentencesOf(line.trim())) {
          k++;
          const low = plain(sentence), runs = this.dayRuns(low, postedAt).filter((r) => !r.week && r.days.some((d) => dayDiff(postedAt, d) > 0));
          if (!runs.length) continue;
          const near = runs.find((r) => r.days.some((d) => dayDiff(postedAt, d) > 0 && inReach(d, 7)));
          // "Schools closed. Tuesday, February 2" and "Friday is a workday.
          // Students do not report" are about that day. "Schools are closed.
          // The game is moved to Thursday" is about today.
          const bare = low.replace(/\b(january|february|march|april|june|july|august|september|october|november|december|jan|feb|mar|apr|may|jun|jul|aug|sept?|oct|nov|dec|(mon|tues?|wed|wednes|thu|thurs?|fri|satur|sun)(day)?|today|tomorrow|on|for|and|the)\b|[^a-z]+/g, ' ').trim().split(' ').filter(Boolean).length < 2;
          const own = bare || (k < undatedAt && /\bthat day\b/.test(undatedText)) || (k <= undatedAt && this.swap(low, cfg.things, ' thing ').indexOf('thing') < 0);
          if (own) about.push(...(near ? near.days : [null]));
          else if (near) days.push(...near.days);
        }
      }
      const said = about.length ? about.filter(Boolean) : days.concat(postedAt, addDays(postedAt, 1));
      new Set(said.map(isoOf)).forEach((d) => say('check', fromISO(d)));
    } else if (undated && undated !== 'open' &&
      // The same news once more, in Spanish, where no day is read.
      // "Spring Break is March 22-26. No school."
      !(undated === 'closed' && out.some((a) => a.net && a.at <= undatedAt)) &&
      !(undatedKind === 'check' && out.some((a) => a.kind !== 'open') && /\b(?:clases?|escuelas?|horas?|retraso|tard[ií]a|tempran[ao])\b/.test(undatedText)) && !out.some((a) => ((a.kind === undatedKind || (undatedKind !== 'closed' && a.like === undatedKind)) && undatedKind !== 'check' && !a.undo) || (a.kind === 'closed' && (undated === 'closed' || dayDiff(postedAt, a.date) <= 0)) || a.ongoing)) {
      const near = out.filter((a) => dayDiff(postedAt, a.date) >= 0);
      // "The delay on Tuesday is cancelled", "We had planned a delay for
      // tomorrow; however, there will be no school".
      const off = near.filter((a) => (a.kind === 'check' && a.undo) ||
        (undated === 'closed' && undatedAt >= a.at && a.kind !== 'open' && (a.kind !== 'check' || a.shut)));
      if (off.length) {
        // "UPDATE: schools are now closed. The two-hour delay announced for
        // Tuesday is no longer in effect." The one day it names is the day.
        const one = undated === 'closed' && new Set(near.map((a) => isoOf(a.date))).size === 1;
        for (const a of near) Object.assign(a, { kind: one ? 'closed' : 'check', line: short, undo: false });
      } else {
        // "Schools are closed and will reopen on Thursday": closed from the
        // day it was posted until then. "Schools are closed. There will be a
        // two-hour delay tomorrow": closed today, by the look of it.
        const back = near.filter((a) => a.kind === 'open' && !a.extra && dayDiff(postedAt, a.date) > 0).map((a) => a.date).sort((a, b) => a - b)[0];
        const today = near.filter((a) => dayDiff(postedAt, a.date) === 0);
        const holiday = this.found(undatedText, cfg.nextDay), far = back && dayDiff(postedAt, back) > 7;
        const sure = back && !far && undated === 'closed' && !holiday && !out.some((a) => a.kind === 'check') &&
          (this.found(undatedText, cfg.thisDay) || /\b(are|is|now|remain|stay)\s+(now\s+|still\s+|all\s+)?closed\b|\bschools? closed\b/.test(undatedText));
        if (!(far && holiday)) {
          // "Schools will not be closed today. We will open on a two-hour delay."
          const undo = today.some((a) => a.undo);
          if (undo) out = out.filter((a) => today.indexOf(a) < 0);
          const stop = back && !far ? back : addDays(postedAt, 2);
          for (let d = postedAt; d < stop; d = addDays(d, 1)) {
            if (!out.some((a) => isoOf(a.date) === isoOf(d) && a.kind !== 'check')) say(sure ? 'closed' : 'check', d, undo);
          }
        }
      }
    }

    // "Schools will be closed Tuesday. We will reopen on Thursday."
    const shut = out.filter((a) => a.kind === 'closed').map((a) => isoOf(a.date)).sort().pop();
    const next = out.filter((a) => a.kind === 'open' && !a.extra && shut && isoOf(a.date) > shut).sort((a, b) => a.date - b.date)[0], again = next && next.date;
    let between = 0;
    if (again) for (let d = addDays(fromISO(shut), 1); d < again; d = addDays(d, 1)) if (weekday(d) % 6) between++;
    if (again && (next.again || between < 2)) {
      for (let d = addDays(fromISO(shut), 1); d < again; d = addDays(d, 1)) out.push({ kind: 'check', date: d, line: short, undo: false });
    }

    // "Winter break has been extended. Students will return on January 11."
    let late = null;
    if (cfg.laterBack && this.found(plain(text), cfg.laterBack)) {
      for (const sentence of sentencesOf(whole)) {
        const low = plain(sentence), at = low.search(/\b(?:return\w*|re-?open\w*|resum\w*|first day back|back)\b/), run = at < 0 ? null : this.dayRuns(low.slice(at), postedAt).filter((x) => !x.week).pop();
        if (run) late = run.days[run.days.length - 1];
      }
    }
    if (late && dayDiff(postedAt, late) <= 21) {
      for (let d = addDays(postedAt, 1); d < late; d = addDays(d, 1)) if (weekday(d) % 6 && !out.some((a) => isoOf(a.date) === isoOf(d))) say('check', d);
    }

    // "Correction: that was sent by mistake. Schools are open." Whatever it
    // takes back is no longer certain; on its own it says nothing.
    const about = this.swap(plain(text), cfg.things, ' thing ');
    if (!out.length && this.found(about, cfg.correction) && (about.indexOf('thing') < 0 || /\b(clos\w+|delay\w*|dismiss\w*|no school|snow day)\b/.test(about))) {
      return [postedAt, addDays(postedAt, 1)].map((d) => ({ kind: 'check', date: d, line: short, undo: true, weak: true }));
    }

    // "The two-hour delay has been cancelled. School will start at the regular
    // time", "We have reversed our decision": of whatever was said before.
    if (!out.length && (back || (whole.length <= 400 && ((openSaid && this.found(plain(text), cfg.openAgain || '$^')) || (about.indexOf('thing') < 0 && this.found(about, cfg.changed)))))) {
      return [postedAt, addDays(postedAt, 1)].map((d) => ({ kind: back && openSaid ? 'open' : 'check', date: d, line: short, undo: true, weak: true, about: back ? back.about : openAbout }));
    }

    // "This is a test of the notification system. All schools closed."
    if (/\bthis is (?:only )?a test\b|\bapril fools?\b/i.test(whole)) for (const a of out) if (a.kind !== 'open') a.kind = 'check';

    // "The delay for tomorrow is cancelled. Schools will open on time."
    if (openSaid) for (const a of out) if (a.kind === 'check' && a.undo) a.kind = 'open';

    // One post, one verdict a day. Something definite beats "back to normal",
    // which beats "not decided" - unless nothing was taken back.
    const weigh = (a) => (['closed', 'delayed_opening', 'early_dismissal'].indexOf(a.kind) >= 0 ? 3
      : a.net ? 0 : a.kind === 'check' && !a.undo ? 2 : a.kind === 'open' ? 1 : 0);
    // "A post says that schools are closed tomorrow. Schools are open
    // tomorrow." Both of one day: neither is to be believed.
    const both = new Set(out.filter((a) => a.kind === 'closed' && out.some((b) => b.kind === 'open' && isoOf(b.date) === isoOf(a.date))).map((a) => isoOf(a.date)));
    if (both.size) out = out.filter((a) => a.kind !== 'open' || !both.has(isoOf(a.date))).map((a) => (a.kind === 'closed' && both.has(isoOf(a.date)) ? Object.assign(a, { kind: 'check', line: short }) : a));

    const seen = Object.create(null);
    return out.filter((a) => {
      const day = isoOf(a.date);
      if (out.some((b) => isoOf(b.date) === day && weigh(b) > weigh(a))) return false;
      if (seen[a.kind + day]) return false;
      return (seen[a.kind + day] = true);
    });
  };

  /** Whether a sentence on one school's feed is about others, and not about it. */
  AlertParser.prototype.namesElse = function (sentence, low, schoolId) {
    const own = this.names.bySchool[schoolId], t = ` ${nameText(low)} `;
    if (!own || own.some((n) => t.indexOf(` ${n} `) >= 0)) return false;
    // "No school at the high school tomorrow", from an elementary school.
    const level = this.names.levels[schoolId];
    if (level && !this.found(low, this.rules.alerts.everyone)) {
      const said = [];
      for (const m of low.matchAll(/\b(elementary|middle|high)\b(?=\s+(?:schools?|students|and|or|levels?)\b)/g)) said.push(m[1]);
      for (const m of low.matchAll(/\bgrades?\s+(k|\d{1,2})\s*(?:-|\u2013|to|through)\s*(\d{1,2})\b/g)) {
        const from = m[1] === 'k' ? 0 : +m[1], to = +m[2];
        if (from <= 5) said.push('elementary');
        if (from <= 8 && to >= 6) said.push('middle');
        if (to >= 9) said.push('high');
      }
      if ((said.length && said.indexOf(level) < 0) || /\b(?:seniors|juniors|sophomores|freshmen)\b/.test(low)) return true;
    }
    // "Edison High School", in Edison: only the whole name tells.
    for (const id in this.names.bySchool) if (this.names.bySchool[id].some((n) => n.indexOf(' ') > 0 && t.indexOf(` ${n} `) >= 0)) return true;
    return (!!this.names.schools && this.names.schools.test(t)) || this.found(sentence, this.rules.alerts.oneSchool) || this.found(sentence, this.rules.alerts.named);
  };

  /** Whether a sentence on the district's own feed names one of its schools. */
  AlertParser.prototype.namesOne = function (sentence, low) {
    if (this.found(sentence, this.rules.alerts.named)) return true;
    // Not the man the holiday is for: "in honor of Dr. Martin Luther King".
    return !!this.names.schools && this.names.schools.test(nameText(low));
  };
  const nameText = (low) => low.replace(/[.,;:()"]+/g, ' ').replace(/\s+/g, ' ')
      .replace(/\b(honor of|honoring|observance of|observing|memory of|birthday of|celebrat\w+|dr) (?:the )?(?:dr )?(?=\S)/g, '$1x');

  /** Whether it is about another district's schools: "Woodbridge schools are closed". */
  AlertParser.prototype.namesOther = function (sentence) {
    if (!this.names.any || !this.rules.alerts.otherDistrict) return false;
    const re = this.re(this.rules.alerts.otherDistrict);
    let m;
    while ((m = re.exec(sentence)) !== null) {
      if (m.index === re.lastIndex) re.lastIndex++;
      const words = plain(m[1]).split(' ');
      if (!words.every((w) => COMMON_NAME.test(w)) && !words.some((w) => this.names.ours.has(w)) && !(this.names.schools && this.names.schools.test(words.join(' ')))) return true;
    }
    return false;
  };

  /**
   * The days a closing is about: the first ones named after it, or the last
   * ones before it. "January 25 - schools will be closed tomorrow" is about
   * the 26th; "Thursday, October 2, all schools will be closed" has nothing
   * after it. `until` marks "closed through Friday", which leaves the days in
   * between to be inferred, so nothing is claimed about them.
   */
  AlertParser.prototype.daysNear = function (before, after, postedAt) {
    const near = this.nearest(before, after, postedAt);
    // "For two days beginning tomorrow"
    const n = /\bfor\s+(?:the\s+next\s+)?(two|three|four|five|[2-5])\s+(?:school\s+)?days\b/.exec(before + ' ' + after);
    if (n && !near.week && near.days.length < 2) {
      const days = near.days.length ? near.days.slice() : [postedAt], most = ({ two: 2, three: 3, four: 4, five: 5 }[n[1]] || +n[1]) + (near.days.length ? 0 : 1);
      const sure = near.days.length && !near.until && /\b(?:beginning|starting|start(?:s|ing)?)\b/.test(before + ' ' + after);
      for (let d = addDays(days[0], 1); days.length < most; d = addDays(d, 1)) {
        if (weekday(d) > 0 && weekday(d) < 6) days.push(d);
      }
      return { days: days, until: !sure };
    }
    return near;
  };

  AlertParser.prototype.nearest = function (before, after, postedAt) {
    const b = this.dayRuns(before, postedAt), a = this.dayRuns(after, postedAt);
    const gap = a.length ? after.slice(0, a[0].at) : '';
    const elsewhere = /\b(thing|mov\w+|reschedul\w+|postpon\w+|updates?|by|held|and (the|our|all))\b/.test(gap);
    if (a.length && (!elsewhere || !b.length)) {
      const last = a[0].days[a[0].days.length - 1];
      if (/\b(until|till|through|thru)( on)? $/.test(gap + ' ') || /\b(until|till|through|thru)( on)?\s*$/.test(gap)) {
        const days = [];
        // "Winter Recess begins December 24, and schools will be closed
        // through January 1": from the 24th, not from today.
        const start = b.length ? b[b.length - 1].days[0] : null;
        for (let d = start && start > postedAt && start < last ? start : postedAt; isoOf(d) <= isoOf(last) && days.length < 15; d = addDays(d, 1)) days.push(d);
        return { days: days, until: true };
      }
      return { days: a[0].days, until: !!a[0].week || !!a[0].until, week: a[0].week, weekday: a[0].weekday };
    }
    const r = b[b.length - 1];
    return r ? { days: r.days, until: !!r.week || !!r.until, week: r.week, weekday: r.weekday } : { days: [], until: false };
  };

  /**
   * Every day, or joined-up list of days, a piece of text names, in order:
   * [{ at, days }]. "Thursday, November 5, and Friday, November 6" is one run
   * of two days; so are "January 26-27" and "Monday and Tuesday".
   *
   * Tolerates the district's real punctuation: "Monday, January, 26."
   */
  AlertParser.prototype.dayRuns = function (low, postedAt) {
    const months = this.rules.months || {}, weekdays = this.rules.weekdays || {};
    const alt = (names) => names.sort((x, y) => y.length - x.length).map(escapeRe).join('|');
    // "sat" and "sun" are ordinary words, and there is no school then anyway.
    const wds = alt(Object.keys(weekdays).filter((n) => n !== 'sat' && n !== 'sun'));
    const re = new RegExp(
      `\\b(${alt(Object.keys(months))})\\.?\\s*,?\\s+(\\d{1,2})(?:st|nd|rd|th)?(?:\\s*,?\\s*(\\d{4}))?(?![0-9])` +
      '|\\b(\\d{1,2})[/.\\-](\\d{1,2})(?:[/.\\-](\\d{2,4}))?(?![0-9])' +
      `|\\b(?:(last|next)\\s+)?(${wds})\\b\\.?` +
      '|\\b(the day after tomorrow|the (?:following|next) (?:school )?day|tomorrow|today|this morning|this afternoon|yesterday)\\b' +
      '|\\b(rest of (?:the|this) (?:school )?week|remainder of the (?:school )?week|(?:all|entire|whole|this|this entire|this whole|next|all next|the following) (?:school )?week)\\b', 'g');

    const marks = [];
    let m;
    while ((m = re.exec(low)) !== null) {
      const at = m.index, end = at + m[0].length;
      let d = null, sort = 'date';
      let slip = false;
      if (m[1] || m[4]) {
        const yr = m[1] ? +(m[3] || 0) : m[6] ? +m[6] + (m[6].length < 3 ? 2000 : 0) : 0;
        const mo = m[1] ? months[m[1]] : +m[4], dy = m[1] ? +m[2] : +m[5];
        d = this.engine.resolveMonthDay(mo, dy, yr, postedAt);
        // "January 12, 2026", posted on January 11, 2027: last year's number.
        const near = yr === postedAt.getUTCFullYear() - 1 && dayDiff(postedAt, d || postedAt) < -200 && this.engine.resolveMonthDay(mo, dy, yr + 1, postedAt);
        if (near && dayDiff(postedAt, near) >= 0 && dayDiff(postedAt, near) <= 7) { d = near; slip = true; }
      } else if (m[10]) {
        sort = 'week';
        d = postedAt;
      } else if (m[8]) {
        sort = 'weekday';
        d = m[7] === 'last' ? addDays(postedAt, -7)
                            : this.engine.nextWeekday(postedAt, weekdays[m[8]], m[7] === 'next');
        // "Due to Tuesday's closing", written on the Wednesday: the last one.
        if (!m[7] && dayDiff(postedAt, d) >= 5 && (/\b(?:due to|because of|after|following|since|from|given)\b[^.;,]{0,40}$/.test(low.slice(0, at)) || /^'s\s+(?:\w+\s+){0,2}(?:clos|snow|delay|storm|cancel)/.test(low.slice(end)))) d = addDays(d, -7);
      } else {
        sort = 'word';
        d = addDays(postedAt, { tomorrow: 1, yesterday: -2, 'the day after tomorrow': 2 }[m[9]] || 0);
        // "Tomorrow and the following day"
        if (/^the (following|next)/.test(m[9])) {
          d = addDays(marks.length ? marks[marks.length - 1].date : postedAt, 1);
          while (weekday(d) % 6 === 0) d = addDays(d, 1);
        }
      }
      // "grades 9-12" and "from 12-1" are not dates.
      if (d && m[4] && !m[6] && Math.abs(dayDiff(postedAt, d)) > 14 && !(/\(\s*$/.test(low.slice(0, at)) && low[at + m[4].length] === '/' && dayDiff(postedAt, d) > 0)) d = null;
      if (!d) continue;
      // "The week of February 8"
      const weekOf = /\bweek\s+of\s+(?:the\s+)?(?:[a-z]+day,?\s+)?$/.test(low.slice(0, at));
      if (weekOf && sort === 'weekday' && /^,?\s+(?:[a-z]+\.?\s+\d|\d)/.test(low.slice(end))) continue;
      if (weekOf) { sort = 'week'; d = weekStart(d); }
      else if (sort === 'week' && /\b(next|following)\b/.test(m[10])) d = addDays(weekStart(d), 7);
      marks.push({ at: at, end: end, date: d, sort: sort, slip: slip });
      if (weekOf) continue;

      // "January 26-28", "January 26 and 27", "January 12, 13, 14 and 15"
      for (let from = d, stop = end; m[1] && from;) {
        const tail = /^\s*(-|\u2013|\u2014|to\b|through\b|thru\b|,?\s*and\b|&|,(?=\s*\d{1,2}(?:st|nd|rd|th)?\s*(?:,|and\b|&|-|\u2013|\.?$)))\s*(?:the\s+(?=\d{1,2}(?:st|nd|rd|th)))?(\d{1,2})(?:st|nd|rd|th)?(?!\d|[:/.]\d|\s*-?\s*(?:am|pm|a\.m|p\.m|hours?|hrs?|min|day|noon)\b)/.exec(low.slice(stop));
        const d2 = tail && this.engine.resolveMonthDay(months[m[1]], +tail[2], m[3] ? +m[3] : 0, postedAt);
        if (!d2 || d2 <= from) break;
        re.lastIndex = stop + tail[0].length;
        marks.push({ at: stop, end: re.lastIndex, date: d2, sort: 'number', span: !/and|&|,/.test(tail[1]) });
        from = d2; stop = re.lastIndex;
      }
    }

    const runs = [];
    let run = null;
    marks.forEach((k, i) => {
      const gap = run ? low.slice(marks[i - 1].end, k.at) : '';
      // The words between two days, without the punctuation: "Tuesday (2/2)
      // and Wednesday", "from Tuesday, February 2, through Thursday".
      const words = gap.replace(/\([^)]*\)/g, ' ').replace(/[(),.:]/g, ' ').replace(/\s+/g, ' ').trim();
      // "Closed today and Wednesday's concert is moved"
      const joined = !/^'s\b/.test(low.slice(k.end)) && /^((and|or|&|\/|plus|as well as)( (also|again|then|possibly|maybe|likely))?|then)?( (on|for))?( the)?$/.test(words);
      const last = run && run.items[run.items.length - 1];
      if (k.sort === 'week') {
        // "Closed tomorrow and for the rest of the week"
        if (run && /^(and|through|thru)\b/.test(words) && joined) { run.more = weekFrom(k.date).filter((d) => d > last.date); return; }
        run = null;
        runs.push({ at: k.at, week: true, items: [], from: k.date });
        return;
      }
      // "Tomorrow, Tuesday, January 26" is one day said three ways, and the
      // written-out date is the one to go by. "Tomorrow, Wednesday and
      // Thursday", said on a Monday, is three days.
      const same = run && k.sort !== 'number' && k.sort !== last.sort && /^[\s,.():\u2013\u2014-]*$/.test(gap) &&
        (k.sort === 'date' || isoOf(last.date) === isoOf(k.date) || (k.sort === 'weekday' && weekday(last.date) === weekday(k.date)));
      if (run && k.sort === 'number') {
        run.items.push({ date: k.date, sort: 'date', span: k.span });
      } else if (same) {
        if (k.sort === 'date') {
          // "Tuesday, January 13", when the 13th is a Wednesday. If a word or
          // a weekday in front of it agrees, the date is right.
          if (isoOf(last.date) !== isoOf(k.date) && !(last.sort === 'weekday' && weekday(last.date) === weekday(k.date))) last.not = last.date;
          last.date = k.date; last.sort = 'date'; last.slip = k.slip;
        }
      } else if (run && /^(-|\u2013|\u2014|(and )?(continuing )?(to|through|thru)( and including)?)( on)?$/.test(words)) {
        run.items.push({ date: k.date, sort: k.sort, span: true });
      } else if (run && /^(until|till)( on)?$/.test(words)) {
        run.items.push({ date: k.date, sort: k.sort, span: true });
        run.until = true;
      } else if (run && joined && (words || /[,)]/.test(gap) || k.sort === last.sort)) {
        run.items.push({ date: k.date, sort: k.sort, span: false, bare: !words });
      } else {
        run = { at: k.at, items: [{ date: k.date, sort: k.sort, span: false, slip: k.slip }] };
        runs.push(run);
      }
    });

    // Through Friday, or next week's five days when it is the weekend.
    function weekFrom(day) {
      const wd = weekday(day), days = [];
      for (let d = wd === 0 ? addDays(day, 1) : wd === 6 ? addDays(day, 2) : day; weekday(d) < 6; d = addDays(d, 1)) days.push(d);
      return days;
    }
    return runs.map((r) => {
      const days = [];
      if (r.week) return { at: r.at, days: weekFrom(r.from), week: true };
      for (const it of r.items) {
        // "Closed Thursday and Friday", posted on a Friday: the next one.
        if (it.sort === 'weekday' && days.length) {
          while (it.date <= days[days.length - 1]) it.date = addDays(it.date, 7);
        }
        if (it.span) {
          for (let d = addDays(days[days.length - 1], 1); d < it.date && days.length < 15; d = addDays(d, 1)) days.push(d);
        }
        days.push(it.date);
      }
      // Two answers to "which day": both of them, and neither for certain.
      const wrong = r.items.find((it) => it.not);
      if (wrong && days.length === 1 && Math.abs(dayDiff(wrong.not, days[0])) <= 14) { days.push(wrong.not); days.sort((a, b) => a - b); }
      // "February 2, Wednesday": one of the two is wrong, if it is one day.
      const odd = r.items.length === 2 && r.items[1].bare && r.items[1].sort !== r.items[0].sort && r.items[1].sort !== 'date';
      return { at: r.at, days: days, until: !!r.until || odd || !!wrong || r.items.some((it) => it.slip), more: r.more,
               weekday: r.items.length === 1 && r.items[0].sort === 'weekday' && isoOf(r.items[0].date) === isoOf(postedAt) };
    });
  };

  /** Parses a /live_feeds response object into merged alerts. */
  AlertParser.prototype.fromFeed = function (json, schoolId, now) {
    schoolId = schoolId || '';
    const posts = (json && json.live_feeds) || [];
    if (!Array.isArray(posts)) return [];

    const freshDays = (this.rules.alerts && this.rules.alerts.freshDays) || 14;
    const nowAnchor = dayIn(this.tz, now || new Date());
    const found = [];

    for (const post of posts) {
      const raw = post.publishing_at || post.formatted_date || '';
      const d = new Date(String(raw).replace(' ', 'T'));
      if (isNaN(d)) continue;
      const postedAnchor = dayIn(this.tz, d);
      const age = dayDiff(postedAnchor, nowAnchor), full = htmlToText(post.status || '').replace(/\s*\n\s*/g, ' ').slice(0, 1200);
      // A make-up day is named months ahead, in the post about the snow day.
      if (age > OPEN_LEAD_DAYS) continue;

      for (const a of this.fromStatus(post.status || '', postedAnchor, schoolId)) {
        // An old post counts only for a day that is still to come.
        if (age > freshDays && isoOf(a.date) < isoOf(nowAnchor)) continue;
        found.push({
          id: `${post.id}-${a.kind}-${isoOf(a.date)}`,
          kind: a.kind, date: isoOf(a.date),
          postedAt: d.toISOString(), text: a.line,
          author: post.author_name || '',
          scope: schoolId ? 'school' : 'district',
          schoolId: schoolId || null,
          undo: !!a.undo, again: a.again || undefined,
          about: a.about, weak: a.weak, ongoing: a.ongoing,
          full: full !== a.line ? full : undefined
        });
      }
    }
    return AlertParser.merge(found);
  };

  // How long a closing that has gone missing from the feed is still believed.
  const MISSING_MINUTES = 30;

  /**
   * Closings this phone already showed that a fresh read of the feed should
   * not drop.
   *
   * A feed hands over its newest posts only, so a closing can slide off the
   * end while it still stands. And a read can be older than the closing: a
   * saved copy somewhere between here and the district, handed out after the
   * post went up. So a missing closing stands for half an hour of trying
   * again. After that, or as soon as the feed shows something posted later,
   * which an older copy could not, it is "read this and check". Never "open":
   * a post that is gone is not the district saying that school is on.
   *
   * @param now  when the feed was read, in milliseconds
   */
  function asGone(a, since) {
    return a.kind === 'check' ? a : Object.assign({}, a, { kind: 'check', missing: since,
      text: `The district posted this, and its page no longer shows it: ${a.text}` });
  }

  AlertParser.prototype.stillStanding = function (saved, json, now) {
    const posts = (json && json.live_feeds) || [];
    if (!Array.isArray(posts) || !posts.length) return saved || [];
    now = now || Date.now();
    const times = posts
      .map((p) => Date.parse(String(p.publishing_at || p.formatted_date || '').replace(' ', 'T')))
      .filter((t) => !isNaN(t));
    if (!times.length) return saved || [];
    const oldest = Math.min(...times), newest = Math.max(...times);
    const there = new Set(posts.map((p) => String(p.id)));
    const out = [];
    for (const a of (saved || [])) {
      const at = postedTime(a);
      if (at < oldest) { out.push(a); continue; }
      // Changed, or taken down. But a full page of newer posts, with one old
      // one pinned under them, is a page the closing has slid off.
      const slid = times.filter((x) => x > at).length >= 8 && times.filter((x) => x < at).length < 3;
      if (there.has(String(a.id).split('-')[0])) continue;
      // Taken down, or never in this copy. The district has not said that
      // school is on, and so neither does the app.
      if (newest > at && !slid) {
        if (a.kind !== 'open') out.push(asGone(a, a.missing || now));
        continue;
      }
      const since = a.missing || now;
      if (now - since < MISSING_MINUTES * 60000) out.push(Object.assign({}, a, { missing: since }));
      else if (a.kind !== 'open') {
        out.push(asGone(a, since));
      }
    }
    return out;
  };

  /**
   * The rest of the feed.
   *
   * The app has always read each school's announcement feed and kept only the
   * closings - about one post in twenty. The other nineteen are the board
   * meeting that moved, the early dismissal on Friday, the concert, the
   * deadline: exactly the things that get forwarded around class group chats
   * because nobody can find them. They were being read and dropped on the
   * floor.
   *
   * Lives on AlertParser because this is where the shape of the feed is
   * already understood, and because the two have to agree about which posts
   * are already covered - see the alertIds argument.
   *
   * @param alertIds ids of posts that already produced a closing alert. Those
   *                 are shown by the alert banner, in stronger words and with
   *                 the date worked out, so repeating them here would be the
   *                 app telling you the same thing twice.
   */
  AlertParser.prototype.announcementsFromFeed = function (json, schoolId, alertIds) {
    const posts = (json && json.live_feeds) || [];
    if (!Array.isArray(posts)) return [];
    const covered = new Set(alertIds || []);
    const cfg = this.rules.alerts || {};
    const keepDays = cfg.announcementDays || 120;
    const most = cfg.announcementCount || 20;
    const nowAnchor = todayIn(this.tz);
    const out = [];

    for (const post of posts) {
      if (covered.has(String(post.id))) continue;
      const raw = post.publishing_at || post.formatted_date || '';
      const d = new Date(String(raw).replace(' ', 'T'));
      if (isNaN(d)) continue;
      const postedAnchor = dayIn(this.tz, d);
      const age = dayDiff(postedAnchor, nowAnchor);
      if (age > keepDays || age < -1) continue;     // -1: a post dated tomorrow is fine

      const body = cleanAnnouncement(htmlToText(post.status || ''));
      if (body.length < 15) continue;               // a bare link or an emoji

      out.push({
        id: String(post.id),
        date: isoOf(postedAnchor),
        postedAt: d.toISOString(),
        title: announcementTitle(body),
        text: body.length > 600 ? body.slice(0, 597) + '...' : body,
        author: post.author_name || '',
        schoolId: schoolId || ''
      });
    }
    out.sort((a, b) => b.date.localeCompare(a.date));
    return out.slice(0, most);
  };

  /**
   * Strips the masthead districts paste at the top of every post.
   *
   * Edison's read "Edison Township Public Schools", then a blank line, then
   * the date, then a blank line, then the actual news. Left in, every single
   * announcement in the app would open with the same two lines and the real
   * first sentence would be pushed out of the preview.
   */
  function cleanAnnouncement(text) {
    let lines = String(text || '').split('\n').map((l) => l.trim()).filter(Boolean);
    // Drop leading lines that are only a date, or only the author's name.
    while (lines.length > 1) {
      const first = lines[0];
      const isDate = /^[A-Z][a-z]+ \d{1,2}, \d{4}$/.test(first) ||
                     /^\d{1,2}\/\d{1,2}\/\d{2,4}$/.test(first);
      const isMasthead = first.length < 60 &&
                         /(public schools|school district|township schools)$/i.test(first);
      if (isDate || isMasthead) { lines.shift(); continue; }
      break;
    }
    return lines.join('\n').trim();
  }

  /** A one-line label: the first sentence, or the first line, whichever is shorter. */
  function announcementTitle(body) {
    const firstLine = String(body || '').split('\n')[0].trim();
    let t = firstLine;
    const stop = /[.!?](?=\s|$)/g;
    let m;
    while ((m = stop.exec(firstLine)) !== null) {
      if (m.index < 15) continue;
      if (m.index > 110) break;
      // "Mr. Lee", "Dec. 17" and "7 p.m." do not end a sentence.
      if (m[0] === '.' && ABBREVIATED.test(firstLine.slice(0, m.index))) continue;
      t = firstLine.slice(0, m.index + 1);
      break;
    }
    return t.length > 110 ? t.slice(0, 107) + '...' : t;
  }
  const ABBREVIATED = /\b(mr|mrs|ms|dr|st|jr|sr|vs|jan|feb|mar|apr|jun|jul|aug|sept|sep|oct|nov|dec|mon|tues|tue|wed|thurs|thu|fri|a\.m|p\.m)$/i;

  /**
   * One alert per (school, kind, date), newest wording kept — then drop any
   * school alert that merely repeats a district one. Every school republishes
   * the district's closing posts, so without this a snow day appears 21 times.
   */
  AlertParser.merge = function (alerts) {
    const best = Object.create(null);
    for (const a of (alerts || [])) {
      // One that is only about an older post must not take the place of news.
      const key = `${a.schoolId || ''}|${a.kind}|${a.date}|${a.weak ? 'weak' : ''}`;
      const prev = best[key];
      if (prev && String(a.postedAt || '') <= String(prev.postedAt || '')) continue;
      best[key] = a;
    }
    // A later "open after all" or "the delay is cancelled" from the same feed
    // replaces what that feed said about the day before. Only the same feed:
    // a school reposting an old "schools are open" must not undo a district
    // closing. `was` and `wasText` remember what was replaced, so the change
    // can be shown, and so a school's copy of the old post goes with it.
    let all = Object.keys(best).map((k) => best[k])
      .sort((a, b) => postedTime(a) - postedTime(b));
    // A correction that names no day counts only against something.
    all = all.filter((u) => !u.weak || all.some((a) => !a.weak && a.date === u.date && postedTime(a) < postedTime(u) &&
      (!u.about || a.kind === u.about) && (a.schoolId || '') === (u.schoolId || '')));
    // "Closed until further notice" ends with the first day they are back.
    all = all.filter((a) => !a.ongoing || !all.some((u) => u.kind === 'open' && u.date <= a.date && postedTime(u) > postedTime(a) &&
      (a.schoolId || '') === (u.schoolId || '')));
    for (const u of all.filter((a) => a.undo)) {
      const old = all.filter((a) => a.date === u.date && postedTime(a) < postedTime(u) &&
        (a.schoolId || '') === (u.schoolId || '') && (u.kind === 'open' || a.kind !== 'closed' || u.weak) && ((u.kind !== 'open' && !u.weak) || !u.about || a.kind === u.about));
      if (!old.length) continue;
      const lost = old.filter((a) => a.kind !== 'open').sort((a, b) => ALERT_RANK[b.kind] - ALERT_RANK[a.kind])[0];
      const from = lost ? { was: lost.kind, wasText: lost.text }
                        : { was: old[0].was, wasText: old[0].wasText };
      if (!u.was && from.was) all[all.indexOf(u)] = Object.assign({}, u, from);
      all = all.filter((a) => old.indexOf(a) < 0);
    }
    const sameText = (a, b) => String(a || '').toLowerCase().replace(/\W+/g, '') ===
                               String(b || '').toLowerCase().replace(/\W+/g, '');
    all = all.filter((a) => !a.schoolId || !all.some((u) => !u.schoolId && u.date === a.date &&
      u.was === a.kind && sameText(u.wasText, a.text)));
    const districtKeys = new Set(all.filter((a) => !a.schoolId).map((a) => `${a.kind}|${a.date}`));
    return all
      .filter((a) => !a.schoolId || !districtKeys.has(`${a.kind}|${a.date}`))
      // It has found what it is about. The schools' feeds are merged with the
      // district's later on, and by then that is gone.
      .map((a) => (a.weak ? Object.assign({}, a, { weak: undefined }) : a))
      .sort((a, b) => b.date.localeCompare(a.date));
  };

  function friendlyDay(iso, tz) {
    const d = fromISO(iso);
    if (!d) return 'soon';
    const n = todayIn(tz);
    const diff = dayDiff(n, d);
    if (diff === 0) return 'today';
    if (diff === 1) return 'tomorrow';
    return 'on ' + fmtDate(d, { weekday: 'long', month: 'long', day: 'numeric' });
  }

  // ---------------------------------------------------------------- exports

  global.SchoolEngine = global.EdisonEngine = {
    AnswerEngine: AnswerEngine,
    AlertParser: AlertParser,
    friendlyDay: friendlyDay,
    levelLabel: levelLabel,
    delayMinutes: delayMinutes,
    delayWords: delayWords,
    // date helpers, exported for the UI and the tests
    dayLabel: dayLabel, inSession: inSession,
    anchor: anchor, isoOf: isoOf, fromISO: fromISO, addDays: addDays,
    dayDiff: dayDiff, weekStart: weekStart, todayIn: todayIn, dayIn: dayIn,
    dateLong: dateLong, dateShort: dateShort, time12: time12,
    normalize: normalize, htmlToText: htmlToText, containsPhrase: containsPhrase,
    editDistance: editDistance
  };
})(typeof window !== 'undefined' ? window : globalThis);
