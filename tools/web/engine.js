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
    return s.replace(/\s+/g, ' ').trim();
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

  function AnswerEngine(pack, rules) {
    this.pack = pack || {};
    this.rules = rules || {};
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
    // one: 66 entries and not a closing, break or early dismissal among
    // them. A sample of twelve districts suggested about half are like this.
    //
    // It matters because without it every weekday looks like a normal school
    // day, and "is there school tomorrow" is answered "yes, open" purely
    // because the date is a Tuesday. That is a guess dressed as a fact, and
    // the day it is wrong is a holiday.
    this.publishesSchoolSchedule = (this.pack.calendar || [])
      .some((e) => SCHEDULE_KINDS.indexOf(e.kind) >= 0);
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
   * "in 3 days", "a week from Monday", "two weeks ago", "the day after
   * Christmas", "the Friday after Thanksgiving", "the week of April 5". These
   * used to be read as today, because the words around the day were not
   * understood and the day itself was never found.
   */
  AnswerEngine.prototype.relativeDate = function (norm, today, school) {
    const one = (d, m, holiday) => ({ start: d, end: d, isRange: false, phrase: m[0].trim(), holiday: !!holiday });
    const edge = '(?:^|[^a-z0-9])';
    let g = capture(norm, edge + 'in ' + COUNT + ' (day|week)s?(?![a-z0-9])');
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
    if (g) {
      const r = from(g[2]);
      if (r) return one(addDays(r.start, g[1] === 'before' ? -1 : 1), g, r.holiday);
    }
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

  /**
   * A holiday whose date changes every year. Some follow a rule ("the third
   * Monday in January"). The rest follow another calendar, and are looked for
   * on the school's own rather than worked out.
   */
  AnswerEngine.prototype.holidayDate = function (norm, today, school) {
    const q = norm.replace(/'/g, '');
    const moving = this.rules.movingHolidays || {}, listed = this.rules.calendarHolidays || {};
    const names = Object.keys(moving).concat(Object.keys(listed)).sort((a, b) => b.length - a.length);
    for (const n of names) {
      if (!containsPhrase(q, n)) continue;
      let dates;
      if (moving[n]) {
        const y = today.getUTCFullYear();
        dates = [y - 1, y, y + 1].map((yr) => movingHoliday(moving[n], yr));
      } else {
        dates = (this.pack.calendar || []).filter((e) =>
          (SCHEDULE_KINDS.indexOf(e.kind) >= 0 || e.kind === 'check') &&
          (e.scope === 'district' || (school && (e.schoolIds || []).indexOf(school.id) >= 0)) &&
          listed[n].some((w) => String(e.title || '').toLowerCase().indexOf(w) >= 0))
          .map((e) => fromISO(e.date)).filter(Boolean);
      }
      const d = likeliest(dates, today);
      return d ? { start: d, end: d, isRange: false, phrase: n, holiday: true } : null;
    }
    return null;
  };

  AnswerEngine.prototype.resolveDate = function (norm, today, school) {
    const R = this.rules;

    // "How many days off in three weeks" counts; it does not name a day.
    if (!COUNTING_RE.test(norm)) {
      const rel = this.relativeDate(norm, today, school);
      if (rel) return rel;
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
      const s = weekStart(today);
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

    let g = capture(norm, `(?:^|[^a-z])(${alt})\\.?\\s+(\\d{1,2})(?:st|nd|rd|th)?(?:\\s*,?\\s*(\\d{4}))?(?![0-9])`);
    if (g) {
      const d = this.resolveMonthDay(months[g[1]], +g[2], g[3] ? +g[3] : 0, today);
      if (d) return { start: d, end: d, isRange: false, phrase: `${g[1]} ${g[2]}` };
    }
    g = capture(norm, `(?:^|[^0-9])(\\d{1,2})(?:st|nd|rd|th)?\\s+(?:of\\s+)?(${alt})\\.?(?:\\s*,?\\s*(\\d{4}))?(?![0-9])`);
    if (g) {
      const d = this.resolveMonthDay(months[g[2]], +g[1], g[3] ? +g[3] : 0, today);
      if (d) return { start: d, end: d, isRange: false, phrase: `${g[1]} ${g[2]}` };
    }

    // 4. bare month name = that whole month. Before the numeric form, matching
    //    the order in Answer-Query.ps1.
    for (const n of monthNames) {
      if (!containsPhrase(norm, n)) continue;
      const mo = months[n];
      let yr = today.getUTCFullYear();
      if (mo < today.getUTCMonth() + 1 - 6) yr++;
      const s = anchor(yr, mo, 1);
      return { start: s, end: addDays(addMonths(s, 1), -1), isRange: true, phrase: n };
    }

    // 5. numeric M/D, M/D/YY
    g = capture(norm, '(?:^|[^0-9])(\\d{1,2})[/\\-](\\d{1,2})(?:[/\\-](\\d{2,4}))?(?![0-9])');
    if (g) {
      let yr = 0;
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
      const d = this.resolveMonthDay(+md[0], +md[1], 0, today);
      if (d) return { start: d, end: d, isRange: false, phrase: n, holiday: true };
    }
    const moved = this.holidayDate(norm, today, school);
    if (moved) return moved;

    // 6. weekday names
    const wd = R.weekdays || {};
    const wdKeys = Object.keys(wd).sort((a, b) => b.length - a.length);
    for (const n of wdKeys) {
      if (!containsPhrase(norm, n)) continue;
      const isNext = matches(norm, `(?:^|[^a-z])next\\s+${escapeRe(n)}`);
      if (matches(norm, `(?:^|[^a-z])(last|past)\\s+${escapeRe(n)}`)) {
        const p = addDays(today, -((weekday(today) - wd[n] + 7) % 7 || 7));
        return { start: p, end: p, isRange: false, phrase: `last ${n}` };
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
    let best = null, bestLen = 0;
    for (const s of (this.pack.schools || [])) {
      const terms = [s.name, s.shortName].concat(s.aliases || []);
      for (let t of terms) {
        t = String(t || '').toLowerCase().trim();
        if (t.length < 2 || t.length <= bestLen) continue;
        if (containsPhrase(norm, t)) { best = s; bestLen = t.length; }
      }
    }
    return best;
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
    // is not enough to send a child out of the door.
    const later = best && best.kind === 'closed' && mine.find((a) =>
      (a.kind === 'delayed_opening' || a.kind === 'early_dismissal') &&
      (a.schoolId || '') === (best.schoolId || '') && postedTime(a) > postedTime(best));
    return later ? Object.assign({}, later, { kind: 'check' }) : best;
  };

  AnswerEngine.prototype.schoolYearEnd = function () {
    let max = '';
    for (const e of (this.pack.calendar || [])) {
      if (e.scope !== 'district') continue;
      const en = e.endDate || e.date;
      if (en > max) max = en;
    }
    return max;
  };

  /**
   * closed | early_dismissal | delayed_opening | regular | weekend | unknown,
   * or 'check': something is on the calendar or in the feed that may mean no
   * school, and the app cannot tell. It says so. A wrong "open" sends a child
   * to a locked building.
   */
  AnswerEngine.prototype.dayInfo = function (dt, school) {
    const wd = weekday(dt);
    if (wd === 0 || wd === 6) return { kind: 'weekend', reason: '', entry: null, alert: null };

    // A live alert outranks the published calendar: a snow closing is exactly
    // the case where the calendar says "normal full day" and is wrong.
    const al = this.alertOn(dt, school);
    if (al) {
      let reason = al.text || '';
      if (reason.length > 160) reason = reason.slice(0, 157) + '...';
      if (al.kind !== 'open') return { kind: al.kind, reason: reason, entry: null, alert: al };

      // "Schools will be open Monday" on a Monday the calendar has off: a
      // make-up day, or a post about something else. Not the app's to settle.
      const cal = this.calendarInfo(dt, school);
      return (cal.kind === 'regular' || cal.kind === 'unknown')
        ? { kind: 'regular', reason: '', entry: null, alert: al }
        : { kind: 'check', reason: reason, entry: null, alert: al };
    }
    return this.calendarInfo(dt, school);
  };

  /**
   * The first day this calendar can speak for. A district read live has
   * nothing from before the day it was read, and "yes, open" about a holiday
   * last month is as wrong as one about next month.
   */
  AnswerEngine.prototype.calendarStart = function () {
    if (this._start === undefined) {
      let min = '';
      for (const e of (this.pack.calendar || [])) {
        if (e.scope === 'district' && (!min || e.date < min)) min = e.date;
      }
      const made = Date.parse(this.pack.generatedAt || '');
      const day = isNaN(made) ? '' : isoOf(dayIn(this.tz, new Date(made)));
      this._start = min && day ? (day < min ? day : min) : min;
    }
    return this._start;
  };

  /** What the published calendar alone says about a weekday. */
  AnswerEngine.prototype.calendarInfo = function (dt, school) {
    const es = this.entriesOn(dt, school);
    const pick = (kinds) => es.find((e) => kinds.indexOf(e.kind) >= 0);

    let e = pick(['closed', 'break']);
    if (e) return { kind: 'closed', reason: e.title, entry: e, alert: null };
    e = pick(['no_school_students']);
    if (e) return { kind: 'closed', reason: e.title, entry: e, alert: null };
    e = pick(['early_dismissal', 'single_session']);
    if (e) return { kind: 'early_dismissal', reason: e.title, entry: e, alert: null };
    e = pick(['delayed_opening']);
    if (e) return { kind: 'delayed_opening', reason: e.title, entry: e, alert: null };
    e = pick(['check']);
    if (e) return { kind: 'check', reason: e.title, entry: e, alert: null };

    const end = this.schoolYearEnd();
    if (end && isoOf(dt) > end) {
      return { kind: 'unknown', reason: 'after the published school year', entry: null, alert: null };
    }
    const start = this.calendarStart();
    if (start && isoOf(dt) < start) {
      return { kind: 'unknown', reason: 'before my calendar starts', entry: null, alert: null };
    }
    return { kind: 'regular', reason: '', entry: null, alert: null };
  };

  const OPEN_KINDS = ['regular', 'early_dismissal', 'delayed_opening'];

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
      if (OPEN_KINDS.indexOf(info.kind) >= 0) return { date: d, info: info, off: off };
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
      .filter((x) => ['closed', 'early_dismissal', 'delayed_opening'].indexOf(x.info.kind) >= 0);
    if (!odd.length) return {};
    if (ctx.level) {
      const mine = all.filter((s) => s.level === ctx.level);
      const hit = odd.filter((x) => x.s.level === ctx.level);
      if (!hit.length) return {};
      if (hit.length === mine.length && hit.every((x) => x.info.kind === hit[0].info.kind)) return { info: hit[0].info };
    }
    const lines = [];
    for (const k of ['closed', 'delayed_opening', 'early_dismissal']) {
      const those = odd.filter((x) => x.info.kind === k).map((x) => x.s);
      if (!those.length) continue;
      const names = [];
      for (const lvl of those.map((s) => s.level).filter((l, i, a) => a.indexOf(l) === i)) {
        const here = those.filter((s) => s.level === lvl);
        if (here.length === all.filter((s) => s.level === lvl).length) names.push(levelLabel(lvl, this.levelLabels));
        else for (const s of here) names.push(s.shortName || s.name);
      }
      lines.push(`${k === 'closed' ? 'Closed' : k === 'delayed_opening' ? 'Delayed opening' : 'Early dismissal'}: ${names.join(', ')}.`);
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

  AnswerEngine.prototype.bellLines = function (ctx, dayKind) {
    let levels;
    if (ctx.level) levels = [ctx.level];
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

  /** For a day that may be off: what was found, and where to make sure. */
  AnswerEngine.prototype.checkAnswer = function (info, date, label, isAre, intent, src) {
    const t = info.alert
      ? `I can't tell whether ${label} ${isAre} open on ${dateLong(date)}. ` +
        `This announcement may be about that day: "${terminated(info.reason)}" Check with the district to be sure.`
      : `I can't tell whether ${label} ${isAre} open on ${dateLong(date)}. ` +
        `The calendar lists "${info.reason}", which may be a day off. Check the district calendar to be sure.`;
    return mk(t, intent, 'check', src, 0.4);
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
    return /\b(closed|closing|cancel+ed|snow day|day off|school off|have off|off (today|tomorrow|from|on|for)|a holiday|no school)\b/.test(n) &&
           (/\bno school\b/.test(n) || !/\bopen\b|\b(there|have|be) school\b/.test(n));
  }

  AnswerEngine.prototype.rSchoolStatus = function (ctx) {
    // Without a published schedule, every weekday looks like a normal school
    // day, so this would answer "yes, open" on Thanksgiving.
    if (!this.publishesSchoolSchedule) return this.noScheduleAnswer('school_status');
    if (!ctx.date && this.asksAboutSomeOtherDay(ctx.norm)) {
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
        const info = this.dayInfo(d, ctx.school);
        if (info.kind === 'weekend') continue;
        const desc = info.kind === 'closed' ? `closed - ${info.reason}`
          : info.kind === 'early_dismissal' ? `early dismissal - ${info.reason}`
          : info.kind === 'delayed_opening' ? `delayed opening - ${info.reason}`
          : info.kind === 'check' ? `check the ${info.alert ? 'announcement' : 'calendar'} - ${info.reason}`
          : info.kind === 'regular' ? 'normal full day' : 'no calendar entry';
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
        { weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' })}.`
        : '\nFrom a district announcement.';
    }

    const yes = asksIfClosed(ctx.norm) ? 'No' : 'Yes', no = yes === 'Yes' ? 'No' : 'Yes';
    switch (info.kind) {
      case 'weekend':
        return mk(`${dateLong(date)} is a ${weekdayName(date)}, so there is no school.`,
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
        let t = `${yes} - ${label} ${isAre} open on ${dateLong(date)}, but it is an early dismissal day (${info.reason}).`;
        const bl = this.bellLines(ctx, 'early_dismissal');
        if (bl) t += '\n' + bl;
        return mk(t + note, 'school_status', 'early_dismissal', src, 0.9);
      }
      case 'delayed_opening': {
        let t = `${yes} - ${label} ${isAre} open on ${dateLong(date)}, on a delayed opening (${info.reason}).`;
        const bl = this.bellLines(ctx, 'delayed_opening');
        if (bl) t += '\n' + bl;
        return mk(t + note, 'school_status', 'delayed_opening', src, 0.9);
      }
      case 'regular':
        return mk(`${yes} - ${label} ${isAre} open on ${dateLong(date)}, a normal full day.` + (some.note || '') + note,
                  'school_status', 'open', src, 0.85);
      default:
        return this.unknownDay(info, date, 'school_status', src);
    }
  };

  AnswerEngine.prototype.rDaySchedule = function (ctx) {
    if (!this.publishesSchoolSchedule) return this.noScheduleAnswer('day_schedule');
    const asked = ctx.scheduleKind;
    const slot = ctx.date || { start: ctx.today, end: ctx.today, isRange: false, phrase: 'today' };

    if (slot.isRange) {
      const hits = [];
      for (let d = slot.start; isoOf(d) <= isoOf(slot.end); d = addDays(d, 1)) {
        const info = this.dayInfo(d, ctx.school);
        if (asked && info.kind === asked) hits.push(`${dateShort(d)} - ${info.reason}`);
        else if ((!asked && ['early_dismissal', 'delayed_opening', 'closed'].indexOf(info.kind) >= 0) ||
                 info.kind === 'check') {
          hits.push(`${dateShort(d)} - ${info.kind === 'check' ? 'check the calendar' : info.kind}: ${info.reason}`);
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

    if (info.kind === effective) {
      let t = `Yes - ${dateLong(date)} is ${article} ${what} (${info.reason}).`;
      const bl = this.bellLines(ctx, effective);
      if (bl) t += '\n' + bl;
      return mk(t, 'day_schedule', effective, src, 0.92);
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
    return mk(t, 'day_schedule', 'no', src, 0.88);
  };

  AnswerEngine.prototype.rBellTimes = function (ctx) {
    const date = (ctx.date && !ctx.date.isRange) ? ctx.date.start : null;
    let dayKind = 'regular', reason = '', note = '';

    if (!date && ctx.scheduleKind) {
      if (ctx.scheduleKind === 'delayed_opening') dayKind = 'delayed_opening';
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
        dayKind = info.kind; reason = info.reason;
      }
    }

    const bl = this.bellLines(ctx, dayKind);
    if (!bl) return mk("I don't have published hours for that.", 'bell_times', 'none', [], 0.3);

    let head;
    if (date) {
      head = dayKind === 'regular' ? `Hours for ${dateLong(date)}:`
        : `${dateLong(date)} is ${dayKind.replace(/_/g, ' ')} (${reason}). Hours:`;
    } else if (dayKind === 'delayed_opening') head = 'Delayed opening hours:';
    else if (dayKind === 'early_dismissal') head = 'Early dismissal / single session hours:';
    else head = 'Regular school hours:';

    let t = `${head}\n${bl}${note}`;
    if (dayKind === 'regular' && !date) {
      t += '\nDelayed opening starts 2 hours later; early dismissal/single session ends early.';
    }
    return mk(t, 'bell_times', dayKind, [this.urls.hours], 0.9, ctx.school ? ctx.school.id : '');
  };

  AnswerEngine.prototype.rNextOccurrence = function (ctx) {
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
      if (!best || e.date < best.date) best = e;
    }

    if (!best) {
      const what = k ? k.replace(/_/g, ' ') : 'schedule change';
      return mk(`Nothing further is published for a ${what} this school year.`,
                'next_occurrence', 'none', [this.urls.events], 0.6);
    }

    const s = fromISO(best.date), e2 = fromISO(best.endDate) || s;
    const days = dayDiff(ctx.today, s);
    const when = days === 0 ? 'today' : days === 1 ? 'tomorrow' : `in ${days} days`;
    let t = `The next one is ${dateRange(s, e2)} - ${best.title} (${when}).`;
    if (['early_dismissal', 'single_session', 'delayed_opening'].indexOf(best.kind) >= 0) {
      const bl = this.bellLines(ctx, best.kind === 'delayed_opening' ? 'delayed_opening' : 'early_dismissal');
      if (bl) t += '\n' + bl;
    }
    return mk(t, 'next_occurrence', best.kind, [best.url], 0.9);
  };

  AnswerEngine.prototype.rBreakDates = function (ctx) {
    let brk = ctx.break_;
    if (!brk) {
      if (matches(ctx.norm, 'last day')) brk = 'summer break';
      else if (matches(ctx.norm, 'first day|when does school start|when does school begin')) brk = '__first__';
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
    const districtOnly = cands.filter((e) => e.scope === 'district');
    if (districtOnly.length) cands = districtOnly;

    const todayKey = isoOf(ctx.today);
    const future = cands.filter((e) => (e.endDate || e.date) >= todayKey).sort((a, b) => a.date.localeCompare(b.date));
    const past = cands.slice().sort((a, b) => b.date.localeCompare(a.date));
    const pick = future[0] || past[0];

    const s = fromISO(pick.date), e2 = fromISO(pick.endDate) || s;
    if (!s) return mk("I couldn't read that calendar entry.", 'break_dates', 'none', [], 0.2);
    const nDays = dayDiff(s, e2) + 1;

    let t = `${pick.title}: ${dateRange(s, e2)}`;
    if (nDays > 1) t += ` (${nDays} days)`;
    t += '.';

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

  /** " Students return Tue, Mar 30." and any day off still in the way. */
  AnswerEngine.prototype.returnLine = function (from, school) {
    const back = this.nextOpenDay(from, school);
    if (!back) return '';
    const extra = back.off.map((x) => `${dateShort(x.date)} (${x.info.reason})`);
    return (extra.length ? ` Schools are also closed ${extra.join(', ')}.` : '') +
           ` Students return ${dateShort(back.date)}.`;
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
    let t = `School is back on ${dateLong(back.date)}.`;
    if (back.info.kind !== 'regular') t += ` That is ${back.info.kind === 'early_dismissal' ? 'an early dismissal day' : 'a delayed opening'} (${back.info.reason}).`;
    const why = back.off.map((x) => x.info.reason).filter((r, i, a) => r && a.indexOf(r) === i);
    if (why.length) t += ` Until then: ${why.join('; ')}.`;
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
    for (const e of (this.pack.calendar || [])) {
      if (wanted.indexOf(e.kind) < 0) continue;
      if (e.scope !== 'district') {
        if (!sid || (e.schoolIds || []).indexOf(sid) < 0) continue;
      }
      const key = e.date + '|' + (e.title || '').toLowerCase();
      const prev = byKey.get(key);
      if (!prev || (prev.scope !== 'district' && e.scope === 'district')) byKey.set(key, e);
    }
    const rows = [...byKey.values()].sort((a, b) => a.date.localeCompare(b.date));

    if (!rows.length) {
      if (!this.publishesSchoolSchedule) return this.noScheduleAnswer('list_occurrences');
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
      t = `${label}: ${rows.length} on this school year's calendar.`;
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

    if (!rows.length) {
      return mk(`Nothing is listed for ${slot.phrase}.`, 'calendar_list', 'none', [this.urls.events], 0.7);
    }
    const lines = rows.map((r) => {
      const s = fromISO(r.date), e = fromISO(r.endDate) || s;
      const d = isoOf(s) === isoOf(e) ? dateShort(s) : `${dateShort(s)}-${dateShort(e)}`;
      return `${d}: ${r.title}`;
    });
    return mk(`${slot.phrase}:\n${lines.join('\n')}`, 'calendar_list', 'list', [this.urls.events], 0.85);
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
      const t = (this.pack.facts && this.pack.facts.length)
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
    const schoolWords = new Set();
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
    const cfg = this.rules.parentAnswers;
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

    // The day first: "MLK Day" is a holiday, not a question about MLK school.
    const usual = (this.pack.schools || []).find((s) => s.id === defaultSchoolId) || null;
    const date = this.resolveDate(norm, t, this.resolveSchool(norm) || usual);
    const rest = date ? withoutPhrase(norm, date.phrase) : norm;

    // "When do middle schools get out", from a parent whose saved school is an
    // elementary: the question is about the middle schools, and the saved
    // school's half day is not theirs.
    const level = this.resolveLevel(norm);
    const fits = (s) => !!s && !(level && s.level && s.level !== level);
    const school = this.resolveSchool(date && date.holiday ? rest : norm) || (fits(usual) ? usual : null);

    const ctx = {
      query: query, norm: norm, today: t, school: school,
      level: level,
      date: date,
      scheduleKind: this.resolveScheduleKind(norm),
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
      if (!ctx.school && previous.schoolId) {
        const last = (this.pack.schools || []).find((s) => s.id === previous.schoolId);
        if (fits(last)) ctx.school = last;
      }
    }

    const scores = this.intentScores(norm);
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

    if (ctx.break_ && !containsPhrase(norm, 'next')) resolver = 'break_dates';
    else if ((containsPhrase(norm, 'next') || containsPhrase(norm, 'upcoming')) && ctx.scheduleKind && !ctx.date) {
      resolver = 'next_occurrence';
    }

    // Counting or enumerating is the list question, however it is worded.
    // Without this, "how many early dismissal days are in this school year"
    // landed on day_schedule, found no date and answered about today. The
    // word list in the rules will always miss a phrasing; this does not,
    // because it keys off the shape of the question, not its vocabulary.
    if (ONE_DAY_RESOLVERS.indexOf(resolver) >= 0 && !ctx.date) {
      if (this.asksForAll(norm) && (ctx.scheduleKind || MULTI_DAY_SUBJECT.test(norm))) {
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
    } else if (/\b(first|last) day of (school|classes|the school year)\b/.test(norm)) {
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
    if ((resolver === 'fact_search' || resolver === 'contact_info') &&
        this.staffNamesSomeone(norm, ctx.school)) {
      resolver = 'staff_lookup';
    }

    // What parents ask and the collection misses. A follow-up that names no
    // topic keeps the last one: "late bus?" then "what about JPS?".
    const said = previous && String(previous.resolver || '');
    const keep = said && said.indexOf(PARENT_ANSWER) === 0 && followUp && !this.namesOwnTopic(norm)
      ? said.slice(PARENT_ANSWER.length) : '';
    const parent = this.staffNamesSomeone(norm, ctx.school) ? null : this.pickParentAnswer(ctx, keep);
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

    const out = parent ? this.rParentAnswer(ctx, parent) : fn.call(this, ctx);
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
      schoolId: ctx.school ? ctx.school.id : ''
    };
    return out;
  };

  // ================================================================ alerts

  function AlertParser(rules, timeZone) {
    this.rules = rules || {};
    this.tz = timeZone || 'America/New_York';
    this.engine = new AnswerEngine({ district: { timeZone: this.tz } }, rules);
    this.compiled = Object.create(null);
  }

  /** Lower case, straight quotes, single spaces: what the patterns expect. */
  function plain(s) {
    return String(s || '').toLowerCase().replace(/[\u2018\u2019\u02bc]/g, "'")
      .replace(/\s+/g, ' ').trim();
  }

  /** "Jan. 26", "Mr. Lee" and "5 p.m." do not end a sentence. */
  function sentencesOf(line) {
    return String(line)
      .replace(/\b(mr|mrs|ms|dr|st|jan|feb|mar|apr|jun|jul|aug|sept|sep|oct|nov|dec|mon|tues|tue|wed|thurs|thu|fri|a\.m|p\.m)\.(?=\s)/gi, '$1')
      .split(/[.!?;\u2022]+(?:\s+|$)/).map((s) => s.trim()).filter(Boolean);
  }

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

  AlertParser.prototype.swap = function (text, patterns, to) {
    return (patterns || []).reduce((t, p) => t.replace(this.re(p), to), text)
      .replace(/\s+/g, ' ').trim();
  };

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
    if ((cfg.reject || []).some((r) => low.indexOf(String(r)) >= 0)) return [];

    const said = [];
    low = this.swap(low, cfg.strip, ' ');

    const back = cfg.resumes ? this.re(cfg.resumes).exec(low) : null;
    if (back) {
      const runs = this.dayRuns(low.slice(back.index), postedAt);
      if (runs.length && SCHOOL_WORD.test(low)) {
        said.push({ kind: 'open', days: runs[0].days, undo: true });
      }
      low = low.slice(0, back.index);
    }

    low = this.swap(low, cfg.things, ' thing ');
    low = this.swap(low, [cfg.thingAt], ' thing ');
    const aboutThing = low.indexOf('thing') >= 0;

    // On the district's own feed, a closing that names one school or one
    // level is not everybody's, and there is no telling whose parent is
    // reading.
    const level = !schoolId && this.found(low, cfg.someSchools);
    const single = !schoolId && !/\b(schools|districts?)\b/.test(low) &&
                   ((level && /\bschool\b/.test(low)) || this.found(sentence, cfg.oneSchool));
    const maybe = this.found(low, cfg.maybe);

    let hits = [];
    const look = (kind, patterns, undo) => {
      for (const p of patterns || []) {
        const re = this.re(p);
        let m;
        while ((m = re.exec(low)) !== null) {
          const at = m.index, end = at + m[0].length;
          if (end === at) { re.lastIndex++; continue; }
          if (hits.some((h) => at < h.end && h.at < end)) continue;
          // "Bus 12 is on a two-hour delay": the delay is the bus's.
          if (aboutThing && kind !== 'closed' && !SCHOOL_WORD.test(low) && !SCHOOL_DELAY.test(m[0])) continue;
          hits.push({ kind: kind, at: at, end: end, text: m[0], undo: undo });
        }
      }
    };
    look('open', cfg.notClosed, true);
    look('check', cfg.calledOff, true);
    look('closed', cfg.kinds.closed, false);
    look('delayed_opening', cfg.kinds.delayed_opening, false);
    look('early_dismissal', cfg.kinds.early_dismissal, false);
    if (!hits.length) look('open', cfg.open, true);
    if (!hits.length && !aboutThing) look('check', cfg.kinds.check, false);

    // "Not closed, but on a two-hour delay" is a delay.
    if (hits.some((h) => !h.undo)) hits = hits.filter((h) => !h.undo);
    hits.sort((a, b) => a.at - b.at);

    hits.forEach((h, i) => {
      const next = i + 1 < hits.length ? hits[i + 1].at : low.length;
      const near = this.daysNear(low.slice(i ? hits[i - 1].end : 0, h.end), low.slice(h.end, next), postedAt);
      const unsure = maybe || single ||
        (level && (h.kind === 'closed' || h.kind === 'open' || this.found(low, cfg.forSome)));
      if (h.kind === 'open' && (unsure || near.until)) return;
      const kind = (unsure || near.until) ? 'check' : h.kind;
      if (!near.days.length && h.kind !== 'open' && (h.undo || kind === 'check' || low.length > 100 ||
                                                     !this.found(h.text, cfg.undated))) return;
      said.push({ kind: kind, days: near.days, undo: h.undo });
    });
    return said;
  };

  /**
   * Alerts in one live-feed post body. postedAt is an anchor date. schoolId is
   * set when the post came from one school's own feed.
   */
  AlertParser.prototype.fromStatus = function (status, postedAt, schoolId) {
    const cfg = this.rules.alerts;
    if (!cfg) return [];
    const text = htmlToText(status);
    if (!text) return [];
    const inReach = (d) => {
      const lead = dayDiff(postedAt, d);
      return lead >= -1 && lead <= (cfg.maxLeadDays || 7);
    };

    let out = [];
    let undated = false, openSaid = false;
    for (const raw of text.split('\n')) {
      const line = raw.trim();
      if (line.length < 8) continue;
      for (const sentence of sentencesOf(line)) {
        for (const r of this.readSentence(sentence, postedAt, schoolId)) {
          if (!r.days.length) { if (r.kind === 'open') openSaid = true; else undated = true; }
          for (const d of r.days) {
            if (inReach(d)) out.push({ kind: r.kind, date: d, line: line, undo: r.undo });
          }
        }
      }
    }

    // "SCHOOLS CLOSED", and no day anywhere near it. Use the one other day the
    // post names, or else today and tomorrow, and leave it to the parent.
    if (undated && !out.length) {
      const all = this.dayRuns(plain(text), postedAt).map((r) => r.days);
      const named = all.find((ds) => ds.some((d) => dayDiff(postedAt, d) > 0 && inReach(d)));
      // "Spring Break is March 22-26. Schools will be closed that week."
      const later = !named && all.some((ds) => dayDiff(postedAt, ds[0]) > 0);
      const line = text.replace(/\s*\n\s*/g, ' ');
      out = (named || (later ? [] : [postedAt, addDays(postedAt, 1)]))
        .map((d) => ({ kind: 'check', date: d, line: line.length > 300 ? line.slice(0, 297) + '...' : line, undo: false }));
    }

    // "The delay for tomorrow is cancelled. Schools will open on time."
    if (openSaid) for (const a of out) if (a.kind === 'check' && a.undo) a.kind = 'open';

    // One post, one verdict a day. Something definite beats "back to normal",
    // which beats "not decided" - unless nothing was taken back.
    const weigh = (a) => (['closed', 'delayed_opening', 'early_dismissal'].indexOf(a.kind) >= 0 ? 3
      : a.kind === 'check' && !a.undo ? 2 : a.kind === 'open' ? 1 : 0);
    const seen = Object.create(null);
    return out.filter((a) => {
      const day = isoOf(a.date);
      if (out.some((b) => isoOf(b.date) === day && weigh(b) > weigh(a))) return false;
      if (seen[a.kind + day]) return false;
      return (seen[a.kind + day] = true);
    });
  };

  /**
   * The days a closing is about: the first ones named after it, or the last
   * ones before it. "January 25 - schools will be closed tomorrow" is about
   * the 26th; "Thursday, October 2, all schools will be closed" has nothing
   * after it. `until` marks "closed through Friday", which leaves the days in
   * between to be inferred, so nothing is claimed about them.
   */
  AlertParser.prototype.daysNear = function (before, after, postedAt) {
    const b = this.dayRuns(before, postedAt), a = this.dayRuns(after, postedAt);
    const gap = a.length ? after.slice(0, a[0].at) : '';
    const elsewhere = /\b(thing|mov\w+|reschedul\w+|postpon\w+|updates?|by|held|and (the|our|all))\b/.test(gap);
    if (a.length && (!elsewhere || !b.length)) {
      const last = a[0].days[a[0].days.length - 1];
      if (/\b(until|till|through|thru)( on)? $/.test(gap + ' ') || /\b(until|till|through|thru)( on)?\s*$/.test(gap)) {
        const days = [];
        for (let d = postedAt; isoOf(d) <= isoOf(last) && days.length < 15; d = addDays(d, 1)) days.push(d);
        return { days: days, until: true };
      }
      return { days: a[0].days, until: false };
    }
    return { days: b.length ? b[b.length - 1].days : [], until: false };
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
      `|\\b(?:(last|next)\\s+)?(${wds})\\b` +
      '|\\b(tomorrow|today|this morning|this afternoon|yesterday)\\b', 'g');

    const marks = [];
    let m;
    while ((m = re.exec(low)) !== null) {
      const at = m.index, end = at + m[0].length;
      let d = null, sort = 'date';
      if (m[1]) {
        d = this.engine.resolveMonthDay(months[m[1]], +m[2], m[3] ? +m[3] : 0, postedAt);
      } else if (m[4]) {
        const yr = m[6] ? +m[6] + (m[6].length < 3 ? 2000 : 0) : 0;
        d = this.engine.resolveMonthDay(+m[4], +m[5], yr, postedAt);
      } else if (m[8]) {
        sort = 'weekday';
        d = m[7] === 'last' ? addDays(postedAt, -7)
                            : this.engine.nextWeekday(postedAt, weekdays[m[8]], m[7] === 'next');
      } else {
        sort = 'word';
        d = addDays(postedAt, { tomorrow: 1, yesterday: -2 }[m[9]] || 0);
      }
      // "grades 9-12" and "from 12-1" are not dates.
      if (d && m[4] && !m[6] && Math.abs(dayDiff(postedAt, d)) > 14) d = null;
      if (!d) continue;
      marks.push({ at: at, end: end, date: d, sort: sort });

      // "January 26-28", "January 26 and 27"
      if (m[1]) {
        const tail = /^\s*(-|\u2013|\u2014|to\b|through\b|thru\b|,?\s*and\b|&)\s*(\d{1,2})(?:st|nd|rd|th)?(?!\d|[:/.]\d|\s*-?\s*(?:am|pm|a\.m|p\.m|hours?|hrs?|min|day|noon)\b)/.exec(low.slice(end));
        const d2 = tail && this.engine.resolveMonthDay(months[m[1]], +tail[2], m[3] ? +m[3] : 0, postedAt);
        if (d2 && d2 > d) {
          re.lastIndex = end + tail[0].length;
          marks.push({ at: end, end: re.lastIndex, date: d2, sort: 'number',
                       span: !/and|&/.test(tail[1]) });
        }
      }
    }

    const runs = [];
    let run = null;
    marks.forEach((k, i) => {
      const gap = run ? low.slice(marks[i - 1].end, k.at) : '';
      const last = run && run.items[run.items.length - 1];
      if (run && k.sort === 'number') {
        run.items.push({ date: k.date, sort: 'date', span: k.span });
      } else if (run && k.sort !== last.sort && /^[\s,.():\u2013\u2014-]*$/.test(gap)) {
        // "tomorrow, Tuesday, January 26" is one day said three ways, and the
        // written-out date is the one to go by.
        if (k.sort === 'date') { last.date = k.date; last.sort = 'date'; }
      } else if (run && /^\s*(-|\u2013|\u2014|to|through|thru)\s*$/.test(gap)) {
        run.items.push({ date: k.date, sort: k.sort, span: true });
      } else if (run && /^(\s*\([^)]*\))?[\s,]*(and|or|&|\/|,)\s*(on\s+)?$/.test(gap)) {
        run.items.push({ date: k.date, sort: k.sort, span: false });
      } else {
        run = { at: k.at, items: [{ date: k.date, sort: k.sort, span: false }] };
        runs.push(run);
      }
    });

    return runs.map((r) => {
      const days = [];
      for (const it of r.items) {
        if (it.span) {
          for (let d = addDays(days[days.length - 1], 1); d < it.date && days.length < 15; d = addDays(d, 1)) days.push(d);
        }
        days.push(it.date);
      }
      return { at: r.at, days: days };
    });
  };

  /** Parses a /live_feeds response object into merged alerts. */
  AlertParser.prototype.fromFeed = function (json, schoolId) {
    schoolId = schoolId || '';
    const posts = (json && json.live_feeds) || [];
    if (!Array.isArray(posts)) return [];

    const freshDays = (this.rules.alerts && this.rules.alerts.freshDays) || 14;
    const nowAnchor = todayIn(this.tz);
    const found = [];

    for (const post of posts) {
      const raw = post.publishing_at || post.formatted_date || '';
      const d = new Date(String(raw).replace(' ', 'T'));
      if (isNaN(d)) continue;
      const postedAnchor = dayIn(this.tz, d);
      if (dayDiff(postedAnchor, nowAnchor) > freshDays) continue;

      for (const a of this.fromStatus(post.status || '', postedAnchor, schoolId)) {
        found.push({
          id: `${post.id}-${a.kind}-${isoOf(a.date)}`,
          kind: a.kind, date: isoOf(a.date),
          postedAt: d.toISOString(), text: a.line,
          author: post.author_name || '',
          scope: schoolId ? 'school' : 'district',
          schoolId: schoolId || null,
          undo: !!a.undo
        });
      }
    }
    return AlertParser.merge(found);
  };

  /**
   * Closings this phone already showed that a fresh read of the feed should
   * not drop. A feed hands over its newest posts only, so a closing can slide
   * off the end while it still stands. One that should be there and is not
   * was taken down, and goes.
   */
  AlertParser.prototype.stillStanding = function (saved, json) {
    const posts = (json && json.live_feeds) || [];
    if (!Array.isArray(posts) || !posts.length) return saved || [];
    const oldest = Math.min(...posts
      .map((p) => Date.parse(String(p.publishing_at || p.formatted_date || '').replace(' ', 'T')))
      .filter((t) => !isNaN(t)));
    return (saved || []).filter((a) => postedTime(a) < oldest);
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
      const key = `${a.schoolId || ''}|${a.kind}|${a.date}`;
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
    for (const u of all.filter((a) => a.undo)) {
      const old = all.filter((a) => a.date === u.date && postedTime(a) < postedTime(u) &&
        (a.schoolId || '') === (u.schoolId || '') && (u.kind === 'open' || a.kind !== 'closed'));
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
    // date helpers, exported for the UI and the tests
    anchor: anchor, isoOf: isoOf, fromISO: fromISO, addDays: addDays,
    dayDiff: dayDiff, weekStart: weekStart, todayIn: todayIn, dayIn: dayIn,
    dateLong: dateLong, dateShort: dateShort, time12: time12,
    normalize: normalize, htmlToText: htmlToText, containsPhrase: containsPhrase,
    editDistance: editDistance
  };
})(typeof window !== 'undefined' ? window : globalThis);
