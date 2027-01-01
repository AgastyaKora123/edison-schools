/*
 * app.js — UI for Schoolo.
 *
 * All the thinking lives in engine.js; this file only renders it and handles
 * the one network call (the district's live feed, for closings).
 */
(function () {
  'use strict';

  const E = window.SchoolEngine || window.EdisonEngine;
  const RULES = window.RULES;

  // The district the app was built with, collected in full: its pages, its
  // bell times, its office numbers. Any other district is read live instead,
  // which gets the calendar and the closings but not the pages - see
  // district.js for why.
  const BUNDLED = window.PACK;
  let PACK = BUNDLED;

  // Districts typed in by hand, because nothing on their websites can be read
  // by a program: the calendar is a picture. See tools/content/hand-packs.json.
  const HAND = ((window.HAND_PACKS || {}).packs) || [];
  // Every district the app carries in full. A question that names a school of
  // one of the others is answered from that one's calendar, not this one's.
  const CARRIED = [BUNDLED].concat(HAND);

  const el = (id) => document.getElementById(id);
  const thread = el('thread');
  const wrap = el('wrap');
  const alertsBox = el('alerts');

  // localStorage can throw (private windows, blocked site data), and the app
  // has to work without it — the saved school is a convenience, not state the
  // answers depend on.
  const store = {
    get(k, d) { try { const v = localStorage.getItem(k); return v === null ? d : v; } catch (e) { return d; } },
    set(k, v) { try { localStorage.setItem(k, v); } catch (e) { /* ignore */ } }
  };

  // A family can have children at more than one school. Older versions saved a
  // single id; carry that forward rather than losing the setting.
  let schoolIds = (function () {
    const many = store.get('schoolIds', '');
    if (many) return many.split(',').filter(Boolean);
    const one = store.get('schoolId', '');
    return one ? [one] : [];
  })();
  const saveSchools = () => store.set('schoolIds', schoolIds.join(','));

  // Closings already shown are kept on the phone, per district, with the time
  // they were read. The evening a closing is posted there is a signal; at
  // 6:45 the next morning there may not be, and forgetting it then would mean
  // answering "open" about a day the app had already said was closed.
  let liveAlerts = [];
  let alertStatus = { state: 'idle', at: null, note: '' };
  let closingsKey = '';
  let lastChecked = null;

  function loadClosings() {
    const key = 'closings:' + ((PACK.district && PACK.district.orgId) || 0);
    if (key === closingsKey) return;
    closingsKey = key;
    let saved = null;
    try { saved = JSON.parse(store.get(key, '') || 'null'); } catch (e) { /* unreadable: start clean */ }
    liveAlerts = (saved && Array.isArray(saved.alerts)) ? saved.alerts : [];
    lastChecked = (saved && saved.at) ? new Date(saved.at) : null;
    alertStatus = { state: 'idle', at: null, note: '' };
  }

  function saveClosings() {
    const today = E.isoOf(E.todayIn(PACK.district.timeZone));
    store.set(closingsKey, JSON.stringify({
      at: lastChecked ? lastChecked.toISOString() : null,
      alerts: liveAlerts.filter((a) => a.date >= today)
    }));
  }

  /**
   * The closings that came with the information file, until the feed they were
   * read from has been read again since. After that the feed is the one to
   * believe: a closing the district has corrected would come back otherwise.
   */
  function packAlerts() {
    const newer = lastChecked && lastChecked > new Date(PACK.generatedAt || 0);
    return (PACK.alerts || []).filter((a) => {
      const sid = a.schoolId || '';
      return !(closingsKey && feedTaken[closingsKey + '|' + sid]) && !(newer && (!sid || schoolIds.indexOf(sid) >= 0));
    });
  }

  // Who works at the saved schools. Read from the school's own staff
  // directory the first time, kept in the phone afterwards, and handed to the
  // engine the same way live closings are - the engine answers from the pack
  // it is given and does not know or care that part of it arrived later.
  let liveStaff = [];

  // The rest of the announcement feed: everything that was not a closing.
  // Kept in the phone so it still answers with no signal, the same way the
  // staff list does - a board meeting announced last Tuesday is just as true
  // on a train with no bars.
  let liveNews = (function () {
    try { return JSON.parse(store.get('news', '') || '[]'); } catch (e) { return []; }
  })();

  // What the last question settled on, kept per school so a follow-up means
  // the same thing for each child.
  let lastContext = {};

  const engine = () => {
    const p = Object.assign({}, PACK);
    p.alerts = E.AlertParser.merge(packAlerts().concat(liveAlerts));
    p.staff = (PACK.staff || []).concat(liveStaff);
    p.announcements = (PACK.announcements || []).concat(liveNews);
    return new E.AnswerEngine(p, RULES, CARRIED, window.DISTRICTS || []);
  };

  /** Set when this district's emergency closings cannot be seen from here. */
  const blind = () => (PACK.closings && PACK.closings.seen === false ? PACK.closings : null);

  const schoolById = (id) => (PACK.schools || []).find((s) => s.id === id) || null;

  // ---------------------------------------------------------------- render

  function esc(s) {
    return String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
  }

  /**
   * Turns phone numbers and email addresses in an answer into things you can
   * tap. "Report an absence" becomes one tap to call instead of copying a
   * number out by hand — the kind of thing a website chatbot cannot give you.
   *
   * Built with real nodes rather than assembled markup, so answer text can
   * never be interpreted as HTML.
   */
  function fillLinkified(parent, text) {
    const re = /(\b\d{3}[-.\s]\d{3}[-.\s]\d{4}(?:\s*(?:x|ext\.?)\s*\d{2,6})?)|([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})/g;
    let last = 0, m;
    while ((m = re.exec(text)) !== null) {
      if (m.index > last) parent.appendChild(document.createTextNode(text.slice(last, m.index)));
      const a = document.createElement('a');
      if (m[1]) {
        const digits = m[1].replace(/[^\d]/g, '');
        const ext = /(?:x|ext\.?)\s*(\d{2,6})/i.exec(m[1]);
        a.href = 'tel:+1' + digits.slice(0, 10) + (ext ? ',' + ext[1] : '');
      } else {
        a.href = 'mailto:' + m[2];
      }
      a.textContent = m[0];
      a.className = 'tapable';
      parent.appendChild(a);
      last = m.index + m[0].length;
    }
    if (last < text.length) parent.appendChild(document.createTextNode(text.slice(last)));
  }

  /**
   * An answer's first line carries the verdict; the bell-time lines that
   * follow are a small table, not prose. Splitting them makes the thing a
   * parent actually wants ("open? closed? what time?") readable at a glance.
   */
  function renderAnswer(a, question) {
    const node = document.createElement('div');
    node.className = 'a';

    // Walk the lines in order, collecting runs of prose and runs of bell
    // times. Order matters: "Regular school hours:" introduces the table and
    // the note about delayed openings follows it, so sorting all prose to the
    // top would read as nonsense.
    const HOUR_RE = /^(.+?):\s(\d{1,2}:\d{2}\s[AP]M\sto\s\d{1,2}:\d{2}\s[AP]M)$/;
    const blocks = [];
    for (const raw of String(a.answer).split('\n')) {
      const line = raw.trim();
      const m = HOUR_RE.exec(line);
      const kind = m ? 'hours' : 'prose';
      const last = blocks[blocks.length - 1];
      if (!last || last.kind !== kind) blocks.push({ kind: kind, items: [] });
      blocks[blocks.length - 1].items.push(m ? [m[1], m[2]] : line);
    }

    const verdict = verdictFor(a);
    if (verdict) {
      const v = document.createElement('span');
      v.className = 'verdict ' + verdict.tone;
      v.innerHTML = '<span class="dot"></span>' + esc(verdict.label);
      node.appendChild(v);
    }

    for (const b of blocks) {
      if (b.kind === 'prose') {
        const text = b.items.join('\n').trim();
        if (!text) continue;
        const p = document.createElement('div');
        p.className = 'body';
        fillLinkified(p, text);
        node.appendChild(p);
      } else {
        const h = document.createElement('div');
        h.className = 'hours';
        for (const [who, when] of b.items) {
          const r = document.createElement('div');
          r.className = 'hour-row';
          r.innerHTML = '<b>' + esc(who) + '</b><span>' + esc(when) + '</span>';
          h.appendChild(r);
        }
        node.appendChild(h);
      }
    }

    const meta = document.createElement('div');
    meta.className = 'meta';

    // The list gives each announcement a line. The whole of them is here.
    let posts = null;
    if (a.posts && a.posts.length) {
      posts = document.createElement('div');
      posts.className = 'sources';
      posts.hidden = true;
      for (const p of a.posts) {
        const one = document.createElement('div');
        one.className = 'post';
        const when = document.createElement('b');
        const d = E.fromISO(p.date);
        when.textContent = d ? E.dateLong(d) : p.date;
        one.appendChild(when);
        fillLinkified(one, p.text || p.title);
        posts.appendChild(one);
      }
      const open = document.createElement('button');
      open.type = 'button';
      open.className = 'srcbtn';
      const label = 'Read ' + (a.posts.length === 1 ? 'the whole announcement' : 'these in full');
      open.textContent = label;
      open.setAttribute('aria-expanded', 'false');
      open.addEventListener('click', () => {
        posts.hidden = !posts.hidden;
        open.setAttribute('aria-expanded', String(!posts.hidden));
        open.textContent = posts.hidden ? label : 'Hide the full text';
      });
      meta.appendChild(open);
      node.appendChild(meta);
      node.appendChild(posts);
    }

    if (a.confidence < 0.5) {
      const w = document.createElement('span');
      w.className = 'lowconf';
      w.textContent = "I'm not confident about this one — please double-check.";
      meta.appendChild(w);
    }
    if (a.sources && a.sources.length) {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = 'srcbtn';
      btn.textContent = 'Where this came from';
      const list = document.createElement('div');
      list.className = 'sources';
      list.hidden = true;
      for (const s of a.sources) {
        const link = document.createElement('a');
        link.href = s; link.target = '_blank'; link.rel = 'noopener';
        link.textContent = s;
        list.appendChild(link);
      }
      btn.addEventListener('click', () => {
        list.hidden = !list.hidden;
        btn.textContent = list.hidden ? 'Where this came from' : 'Hide sources';
      });
      meta.appendChild(btn);
      node.appendChild(meta);
      node.appendChild(list);
    } else if (meta.childNodes.length) {
      node.appendChild(meta);
    }

    return node;
  }

  function verdictFor(a) {
    if (a.intent !== 'school_status' && a.intent !== 'day_schedule') return null;
    switch (a.kind) {
      // Said by a calendar alone, with nobody to ask about this morning.
      case 'open':            return { tone: 'ok',   label: /scheduled to be open/.test(a.answer) ? 'Scheduled school day' : 'School is open' };
      case 'closed':          return { tone: 'bad',  label: 'No school' };
      case 'weekend':         return { tone: 'bad',  label: 'No school' };
      case 'early_dismissal': return { tone: 'warn', label: 'Early dismissal' };
      case 'delayed_opening': return { tone: 'warn', label: 'Delayed opening' };
      case 'in_session':      return { tone: 'warn', label: 'School is open, check the time' };
      case 'check':           return { tone: 'warn', label: 'Check first' };
      default: return null;
    }
  }

  // Set once the parent asks something, so a background update never reloads
  // the page out from under an answer they are reading.
  let asked = false;

  // Whether anybody has been through the first screen, now or before.
  let settled = schoolIds.length > 0 || store.get('welcomed', '') === '1';

  // Set when the saved district could not be read and there is no copy of it.
  let bootFailed = false;

  /**
   * Every typed question goes to Schoolo when Schoolo is available.
   *
   * It used to be the other way round: rules first, Schoolo behind a button.
   * That meant each new way of phrasing something needed a new rule, and the
   * rules could not spell-check, could not tell "is today an early dismissal"
   * from "list the early dismissals", and never would. The model handles the
   * wording; the tools give it the exact dates, times and numbers. The rules
   * engine still runs the summary at the top of the screen — instant, free
   * and working with no signal — and still answers everything if Schoolo
   * cannot be reached.
   */
  async function ask(text) {
    const q = String(text || '').trim();
    if (!q) return;
    asked = true;

    showQuestion(q);

    // Somebody who may be in danger gets the same words at once, whatever
    // else is available to answer with.
    const urgent = engine().safetyAnswer(q);
    if (urgent) { showAnswer(urgent, q); return; }

    // About a school in another district the app carries: only its own
    // calendar will do, and only the rules know to reach for it.
    const id = schoolIds[0] || '';
    // And a district typed in by hand has its answers written out already.
    if (PACK.handMade || engine().elsewhere(E.normalize(q), lastContext[id] || null) || engine().stranger(E.normalize(q))) { answerFromRules(q); return; }

    const s = await getSampler();
    if (s) {
      const ok = await schooloAnswer(q, s);
      if (ok) return;
    }
    answerFromRules(q);
  }

  function showQuestion(q) {
    for (const id of ['glance', 'ways', 'intro', 'try-label', 'chips', 'disclaimer']) {
      const n = el(id);
      if (n) n.hidden = true;
    }
    const qn = document.createElement('div');
    qn.className = 'q';
    qn.textContent = q;
    wrap.appendChild(qn);
    el('ask').value = '';
    autosize();
    requestAnimationFrame(() => { thread.scrollTop = thread.scrollHeight; });
  }

  /** Said by a screen reader. Nothing on the screen changes. */
  function announce(text) {
    const n = el('said');
    if (!n) return;
    n.textContent = '';
    setTimeout(() => { n.textContent = text; }, 60);
  }

  function showAnswer(a, q) {
    wrap.appendChild(renderAnswer(a, q));
    announce(a.answer);
    requestAnimationFrame(() => { thread.scrollTop = thread.scrollHeight; });
  }

  /** Returns true if Schoolo answered; false to fall back to the rules. */
  async function schooloAnswer(question, s) {
    const node = document.createElement('div');
    node.className = 'a claude';
    const badge = document.createElement('span');
    badge.className = 'claude-badge';
    badge.textContent = 'Schoolo';
    const body = document.createElement('div');
    body.className = 'body thinking';
    body.textContent = 'Thinking…';
    node.appendChild(badge);
    node.appendChild(body);
    wrap.appendChild(node);
    thread.scrollTop = thread.scrollHeight;

    let started = false;
    try {
      const limits = await s.limits().catch(() => null);
      const opts = {
        modelTier: 'quick',
        onText: ({ text }) => {
          started = true;
          body.classList.remove('thinking');
          body.textContent = text;
          thread.scrollTop = thread.scrollHeight;
        }
      };
      let prompt = buildPrompt(question);
      if (limits && limits.tools) {
        opts.tools = schooloTools();
      } else {
        // No tools here: hand over the closest pages instead.
        prompt += '\n\n--- DISTRICT INFORMATION ---\n' +
                  contextFor(question, 14000) + '\n--- END ---\n';
        opts.cache = { gcTime: 300000 };
      }
      await s(prompt, opts);
      badge.textContent = 'Schoolo · from the district\'s own pages';
      announce(body.textContent);
      return true;
    } catch (err) {
      const code = (err && err.code) || 'upstream_error';
      if (code === 'rate_limited') {
        body.classList.remove('thinking');
        body.textContent = 'Schoolo is busy. Here is what the app knows:';
        return false;                 // rules answer underneath
      }
      if (started && err && err.text) {
        body.textContent = err.text;
        badge.textContent = 'Schoolo · cut off';
        return true;
      }
      node.remove();                  // say nothing about it; just answer
      return false;
    }
  }

  /** The offline answer: instant, exact, and limited to what it has rules for. */
  function answerFromRules(q) {
    try {
      const eng = engine();
      // With children at several schools, answer for each and show the
      // answer once if they agree. Two children at the same level usually
      // get one answer; an elementary and a high schooler get two, which is
      // exactly what the parent needs to see.
      const ids = schoolIds.length ? schoolIds : [''];
      const results = ids.map((id) => ({
        id: id,
        a: eng.answer(q, undefined, id, lastContext[id] || null)
      }));
      for (const r of results) lastContext[r.id] = r.a.context;

      const unique = [];
      for (const r of results) {
        const same = unique.find((u) => u.a.answer === r.a.answer);
        if (same) same.ids.push(r.id);
        else unique.push({ a: r.a, ids: [r.id] });
      }

      const aloud = [];
      for (const u of unique) {
        if (unique.length > 1) {
          const names = u.ids.map((id) => {
            const s = schoolById(id);
            return s ? s.shortName : 'All schools';
          }).join(' · ');
          const lbl = document.createElement('div');
          lbl.className = 'ans-school';
          lbl.textContent = names;
          wrap.appendChild(lbl);
          aloud.push(names + ':');
        }
        wrap.appendChild(renderAnswer(u.a, q));
        aloud.push(u.a.answer);
      }
      announce(aloud.join('\n'));
    } catch (err) {
      wrap.appendChild(renderAnswer({
        answer: 'Something went wrong answering that. Try rewording it.',
        intent: 'error', kind: 'error', sources: [], confidence: 0
      }));
      if (window.console) console.error(err);
    }
    requestAnimationFrame(() => { thread.scrollTop = thread.scrollHeight; });
  }

  // ---------------------------------------------------------------- ask Claude

  /*
   * The built-in answers are exact and instant and work with no signal, so
   * they go first. But they only cover what someone thought to write a rule
   * for. When the app is unsure — or plainly could not find anything — it can
   * hand the question to Claude, along with the district pages that look
   * closest, and get a real answer back.
   *
   * It runs on the reader's own Claude account, so it asks their permission
   * the first time and only ever on a deliberate tap. If they say no, or they
   * are not signed in, the button simply is not there and everything else
   * still works.
   */
  // The promise is memoised, not its result: resolving can take ten seconds,
  // and several answers may ask at once. Caching the result would hand the
  // later callers a null that only meant "not resolved yet".
  let samplerPromise = null;

  function getSampler() {
    if (!samplerPromise) {
      samplerPromise = (window.claude && typeof window.claude.use === 'function')
        ? Promise.resolve(window.claude.use('sample')).catch(() => null)
        : Promise.resolve(null);
    }
    return samplerPromise;
  }

  /** The district pages most likely to hold the answer, as plain text. */
  function contextFor(question, limit) {
    const eng = engine();
    const terms = E.normalize(question).split(' ').filter((w) => w.length > 2);
    const school = schoolIds.length ? schoolById(schoolIds[0]) : null;
    const hits = eng.factMatches(terms, school, [], 5);
    let out = '';
    for (const h of hits) {
      const piece = `\n### ${h.fact.title}\n(${h.fact.url})\n${h.fact.text}\n`;
      if (out.length + piece.length > limit) break;
      out += piece;
    }
    return out;
  }

  /**
   * The app's own lookups, handed to Schoolo as things it can call.
   *
   * This is the part that matters. A rule per phrasing never finishes —
   * "list early dismissal days" needed its own rule, and the next way someone
   * phrases it will need another. Giving the model the lookups instead means
   * it handles the wording and the data handles the facts, which is the only
   * split that holds up. Dates, times and phone numbers always come from
   * here, never from the model's own recollection.
   */
  function schooloTools() {
    const eng = engine();

    const describeDay = (iso, school) => {
      const d = E.fromISO(iso);
      if (!d) return { error: 'Date must look like 2026-11-25.' };
      const info = eng.dayInfo(d, school || null);
      const out = {
        date: iso,
        weekday: E.dateLong(d).split(',')[0],
        status: info.kind,
        reason: info.reason || null
      };
      if (E.inSession(info)) {
        out.status = 'open';
        out.note = info.entry.say;
        return out;
      }
      if (info.kind === 'check') {
        out.note = 'This may be a day off and the app cannot tell. Do not say school is open or closed: ' +
          'quote the reason and tell the parent to check with the district.';
        return out;
      }
      const field = info.kind === 'delayed_opening' ? 'delayed'
                  : info.kind === 'early_dismissal' ? 'early' : 'regular';
      if (info.kind !== 'closed' && info.kind !== 'weekend') {
        out.hours = {};
        for (const b of (PACK.bells || [])) {
          const span = b[field];
          if (span && span.start) {
            out.hours[E.levelLabel(b.level)] = E.time12(span.start) + ' to ' + E.time12(span.end);
          }
        }
      }
      return out;
    };

    const findSchool = (name) => {
      if (!name) return null;
      return eng.resolveSchool(E.normalize(String(name)));
    };

    return [
      {
        name: 'school_day',
        description: 'What kind of school day a given date is: open, closed, early dismissal, ' +
          'delayed opening, weekend, or "check" when it may be a day off and the app cannot tell, ' +
          'with the reason and the bell times that apply. ' +
          'Use this for any question about a specific day.',
        inputSchema: {
          type: 'object',
          properties: {
            date: { type: 'string', description: 'The date, as 2026-11-25.' },
            school: { type: 'string', description: 'Optional school name.' }
          },
          required: ['date']
        },
        execute: (input) => describeDay(String(input.date || ''), findSchool(input.school))
      },
      {
        name: 'special_days',
        description: 'Every day in the school year that is not a normal full day. ' +
          'Returns a list with dates, what each is, and whether it has passed. ' +
          'Use this for "list all", "how many are left", or planning questions.',
        inputSchema: {
          type: 'object',
          properties: {
            kind: {
              type: 'string',
              description: 'One of: closed, early_dismissal, delayed_opening, break, all.'
            }
          }
        },
        execute: (input) => {
          const k = String(input.kind || 'all').toLowerCase();
          const want = k === 'closed' ? ['closed', 'no_school_students']
            : k === 'break' ? ['break']
            : k === 'early_dismissal' ? ['early_dismissal', 'single_session']
            : k === 'delayed_opening' ? ['delayed_opening']
            : ['closed', 'break', 'no_school_students', 'check', 'early_dismissal', 'single_session', 'delayed_opening'];
          const today = E.isoOf(eng.today());
          return (PACK.calendar || [])
            .filter((e) => e.scope === 'district' && want.indexOf(e.kind) >= 0)
            .sort((a, b) => a.date.localeCompare(b.date))
            .map((e) => ({
              date: e.date,
              through: e.endDate !== e.date ? e.endDate : undefined,
              what: e.title,
              kind: e.kind,
              passed: (e.endDate || e.date) < today
            }));
        }
      },
      {
        name: 'school_contact',
        description: "A school's address, phone, fax and website. Use this for any " +
          'question about reaching a school, including reporting an absence.',
        inputSchema: {
          type: 'object',
          properties: { school: { type: 'string', description: 'The school name.' } },
          required: ['school']
        },
        execute: (input) => {
          const s = findSchool(input.school);
          if (!s) return { error: 'No school by that name. Ask search_pages instead.' };
          const c = (PACK.contacts || []).find((x) => x.schoolId === s.id) || {};
          return {
            school: s.name, level: E.levelLabel(s.level),
            address: c.address || null, phone: c.phone || null,
            fax: c.fax || null, website: s.url,
            otherNumbers: (c.phones || []).filter((p) => p !== c.phone),
            emails: c.emails || []
          };
        }
      },
      {
        name: 'search_pages',
        description: "Search the district's and schools' published pages. Returns the " +
          'closest few with their text and web address. Use this for policies, ' +
          'programmes, services and anything not about dates or contacts.',
        inputSchema: {
          type: 'object',
          properties: { query: { type: 'string', description: 'What to look for.' } },
          required: ['query']
        },
        execute: (input) => {
          const terms = E.normalize(String(input.query || '')).split(' ').filter((w) => w.length > 2);
          const school = schoolIds.length ? schoolById(schoolIds[0]) : null;
          return eng.factMatches(terms, school, [], 4).map((h) => ({
            title: h.fact.title,
            url: h.fact.url,
            text: String(h.fact.text || '').slice(0, 1800)
          }));
        }
      },
      {
        name: 'who_works_here',
        description: "Look up staff at the school from its own published directory. " +
          'Search by surname, by first and last name, or by what someone does ' +
          '("science", "nurse", "principal", "band"). Returns names, job titles ' +
          'and departments. It does NOT return email addresses or phone numbers: ' +
          'the district does not publish them for most staff, so for contacting ' +
          'someone give the school office number from school_contact and the ' +
          "school's own web address, and say the app does not hold staff emails. " +
          'Never guess an address from a name pattern.',
        inputSchema: {
          type: 'object',
          properties: { query: { type: 'string', description: 'A name, or a subject or job.' } },
          required: ['query']
        },
        execute: (input) => {
          const school = schoolIds.length ? schoolById(schoolIds[0]) : null;
          const norm = E.normalize(String(input.query || ''));
          const hit = eng.staffMatches(norm, school);
          const rows = hit.people.slice(0, 10).map((p) => ({
            name: p.name, title: p.title, department: p.department
          }));
          if (rows.length) return { matched: hit.byName ? 'name' : 'role', people: rows };
          // The near-miss list is the useful part of finding nothing: a
          // surname one letter out is the common case, not a rare one.
          const near = eng.staffNearMisses(norm, school).map((p) => ({
            name: p.name, title: p.title, department: p.department
          }));
          return {
            matched: 'none',
            peopleOnTheList: eng.staffFor(school).length,
            didYouMean: near
          };
        }
      },
      {
        name: 'recent_announcements',
        description: "What the school and district have actually announced lately - " +
          'the feed their own Live Feed page is built from. Use it for anything ' +
          'that would have been posted rather than printed: a meeting that moved, ' +
          'a concert, a deadline, a sign-up, a celebration. Also use it to check ' +
          'whether a published page has been overtaken by something newer. ' +
          'Give a query to search them, or leave it out for the most recent.',
        inputSchema: {
          type: 'object',
          properties: { query: { type: 'string', description: 'Optional: what to look for.' } }
        },
        execute: (input) => {
          const school = schoolIds.length ? schoolById(schoolIds[0]) : null;
          const q = String(input.query || '').trim();
          const pick = q
            ? eng.announcementMatches(
                E.normalize(q).split(' ').filter((w) => w.length > 2), school, 4)
            : eng.announcementsFor(school).slice(0, 4);
          return pick.map((p) => ({ posted: p.date, text: p.text }));
        }
      }
    ];
  }

  function buildPrompt(question) {
    const eng = engine();
    const today = eng.today();
    const mine = schoolIds.map(schoolById).filter(Boolean).map((s) => s.name);

    let p = 'You are Schoolo, answering questions for a parent in ' + districtName() + '.\n';
    p += 'Today is ' + E.dateLong(today) + '.\n';
    if (mine.length) p += 'Their children attend: ' + mine.join(', ') + '.\n';

    p += '\nYou have tools that read the district\'s own information. Use them rather than ';
    p += 'answering from memory:\n';
    p += '- school_day for anything about a particular date\n';
    p += '- special_days to list closings, early dismissals or breaks\n';
    p += '- school_contact for a school\'s phone, address or absence line\n';
    p += '- who_works_here for a teacher, the nurse, the principal, or who teaches a subject\n';
    p += '- recent_announcements for anything the school would have posted rather than printed\n';
    p += '- search_pages for policies, programmes and everything else\n';
    p += '\nCall as many as you need. Work out dates yourself before calling: if they say ';
    p += '"next Tuesday", convert it using today\'s date above.\n';
    p += '\nWhen a page and an announcement disagree, the announcement is newer and wins — ';
    p += 'say so, and give the date it was posted. A published page can be months old.\n';
    p += '\nNever invent a date, a time or a phone number — if a tool did not give it to you, ';
    p += 'say you could not find it and point them to ' + (siteHost() || "the district's website") + " or their school office.\n";
    p += 'Never guess a staff email address, including from a pattern you have seen elsewhere. ';
    p += 'The district does not publish most of them; give the office number instead.\n';
    p += 'Answer in two to four short sentences, plainly, for a parent in a hurry. ';
    p += 'No headings and no bullet points unless you are listing dates, which you may list ';
    p += 'one per line.\n';
    p += '\nThe parent asks: ' + question;
    return p;
  }


  // ---------------------------------------------------------------- glance

  /**
   * The opening view answers the two questions a parent has before they have
   * thought of a question: is there school, and what time. A chatbot on a
   * website cannot do this — it waits to be asked.
   *
   * Today is always shown. Tomorrow is shown too, because by evening that is
   * the one that matters, and because a closing announced this afternoon is
   * about tomorrow.
   */
  // The worst status across the children drives the headline, so a closure at
  // one school is never hidden behind "open" at another.
  const RANK = { closed: 4, check: 3, delayed_opening: 2, early_dismissal: 1, weekend: 4, unknown: 0.5, regular: 0 };

  /**
   * One day for every school this family follows. A saved school the pack no
   * longer has is skipped, and with none left the day is the district's.
   */
  function dayForAll(eng, date) {
    let schools = schoolIds.map(schoolById).filter(Boolean);
    if (!schools.length) schools = [null];
    const infos = schools.map((s) => ({ school: s, info: eng.dayInfo(date, s) }));
    const worst = infos.slice().sort((a, b) => (RANK[b.info.kind] || 0) - (RANK[a.info.kind] || 0))[0].info;
    const differ = infos.some((x) => x.info.kind !== worst.kind);
    // With no school picked, a day that is different at some of them.
    const some = (!schools[0] && worst.kind === 'regular') ? eng.someSchools(date, { school: null }) : {};
    return { infos: infos, worst: worst, differ: differ, some: some.lines || '' };
  }

  /** Said in place of "open" when nothing published says so. */
  function dontKnow(eng, info) {
    return 'I can’t tell whether there is school' + (eng.publishesSchoolSchedule
      ? ': ' + info.reason + '.'
      : '. ' + districtName() + ' publishes events here but not its days off.');
  }

  function renderGlance() {
    const box = el('glance');
    if (!box) return;
    box.innerHTML = '';

    const eng = engine();
    const today = eng.today();
    const days = [
      { when: 'Today', date: today },
      { when: 'Tomorrow', date: E.addDays(today, 1) }
    ];

    const card = document.createElement('div');
    card.className = 'glance';

    days.forEach((d, idx) => {
      const all = dayForAll(eng, d.date);
      const infos = all.infos, worst = all.worst;

      let tone = 'ok', head = blind() ? 'Scheduled school day' : 'School is open';
      if (worst.kind === 'weekend') { tone = 'bad'; head = 'No school'; }
      else if (worst.kind === 'closed') { tone = 'bad'; head = worst.entry && /\bmake[- ]?up\b/i.test(worst.reason) ? 'No school, unless it is needed' : 'No school'; }
      else if (worst.kind === 'delayed_opening') { tone = 'warn'; head = 'Delayed opening'; }
      else if (worst.kind === 'early_dismissal') { tone = 'warn'; head = 'Early dismissal'; }
      else if (worst.kind === 'check') {
        tone = 'warn';
        head = E.inSession(worst) ? 'School is open, check the time' : worst.alert ? 'Check the announcement' : 'Check the calendar';
      }
      else if (worst.kind === 'unknown') {
        tone = 'unknown';
        head = eng.publishesSchoolSchedule ? 'Not on the calendar' : 'No school calendar to go by';
      }
      else if (all.some) { tone = 'warn'; head = 'Open, but not the same everywhere'; }

      // Closed for one child and not for the other: say whose.
      if (all.differ) {
        head += ' at ' + infos.filter((x) => x.info.kind === worst.kind)
          .map((x) => x.school.shortName).join(' and ');
      }

      const day = document.createElement('div');
      day.className = 'glance-day' + (idx > 0 ? ' muted' : '');

      const when = document.createElement('div');
      when.className = 'glance-when';
      when.innerHTML = esc(d.when) + ' <em>' + esc(E.dateShort(d.date)) + '</em>';
      day.appendChild(when);

      const h = document.createElement('div');
      h.className = 'glance-head ' + tone;
      h.innerHTML = '<span class="dot"></span>' + esc(head);
      day.appendChild(h);

      // Times, per school when they differ.
      if (infos.some((x) => x.info.kind !== 'weekend' && x.info.kind !== 'closed')) {
        const rows = document.createElement('div');
        rows.className = 'glance-rows';
        const seen = [];
        for (const { school, info } of infos) {
          // No times for a day that is off, or may be.
          if (['check', 'closed', 'weekend', 'unknown'].indexOf(info.kind) >= 0 || eng.otherDelay(info, school && school.level)) continue;
          const level = school ? school.level : null;
          const levels = level ? [level] : ['elementary', 'middle', 'high'];
          for (const lvl of levels) {
            const bell = eng.bellFor(school, lvl);
            if (!bell) {
              // No hours of its own, and a dismissal time on the calendar.
              const end = school && info.kind === 'early_dismissal' && info.entry && info.entry.endTime;
              if (!end) continue;
              const r = document.createElement('div');
              r.className = 'glance-row';
              r.innerHTML = '<b>' + esc(school.shortName) + '</b><span>until ' + esc(E.time12(end)) + '</span>';
              rows.appendChild(r);
              continue;
            }
            const span = info.kind === 'delayed_opening' ? bell.delayed
                       : info.kind === 'early_dismissal' ? bell.early
                       : bell.regular;
            if (!span || !span.start) continue;
            const label = school ? school.shortName : E.levelLabel(lvl);
            const text = E.time12(span.start) + ' – ' + E.time12(span.end);
            const key = label + text;
            if (seen.indexOf(key) >= 0) continue;
            seen.push(key);
            const r = document.createElement('div');
            r.className = 'glance-row';
            r.innerHTML = '<b>' + esc(label) + '</b><span>' + esc(text) + '</span>';
            rows.appendChild(r);
          }
        }
        if (rows.childNodes.length) day.appendChild(rows);
      }

      if (all.some) {
        const which = document.createElement('div');
        which.className = 'glance-why';
        which.textContent = all.some + ' Choose your schools in Settings to see theirs.';
        day.appendChild(which);
      }

      if (worst.reason) {
        const why = document.createElement('div');
        why.className = 'glance-why';
        why.textContent = worst.kind === 'unknown' ? dontKnow(eng, worst)
          : worst.elsewhere
          ? worst.elsewhere + (/ and /.test(worst.elsewhere) ? ' list “' : ' lists “') + worst.reason +
            '” as a day off. ' + (schoolIds.length ? 'Your school’s own calendar doesn’t mention it.'
                                                  : 'Choose your schools in Settings to see theirs.')
          : (worst.entry && worst.entry.say) ? worst.entry.say
          : (worst.kind === 'check' && !worst.alert)
          ? 'The calendar lists “' + worst.reason + '”, which may be a day off.'
          : worst.reason;
        if (worst.kind === 'unknown' && eng.urls.calendar) {
          const a = document.createElement('a');
          a.href = eng.urls.calendar;
          a.target = '_blank';
          a.rel = 'noopener';
          a.textContent = 'Check the district’s calendar';
          why.appendChild(document.createTextNode(' '));
          why.appendChild(a);
          why.appendChild(document.createTextNode('.'));
        }
        day.appendChild(why);
      }

      // What is actually happening at their schools — spirit week, picture
      // day, a concert. The district publishes these per school and we
      // already collect them; they were just never being shown.
      const key = E.isoOf(d.date);
      const evts = [];
      for (const e of (PACK.calendar || [])) {
        if (e.kind !== 'event') continue;
        const ends = e.endDate || e.date;
        if (!(key >= e.date && key <= ends)) continue;
        if (e.scope === 'district') { evts.push({ title: e.title, who: null }); continue; }
        for (const id of (e.schoolIds || [])) {
          if (schoolIds.indexOf(id) < 0) continue;
          const s = schoolById(id);
          evts.push({ title: e.title, who: s ? s.shortName : null });
        }
      }

      if (evts.length) {
        const box = document.createElement('div');
        box.className = 'glance-events';
        const h = document.createElement('div');
        h.className = 'evt-head';
        h.textContent = evts.length === 1 ? 'Also on' : 'Also on (' + evts.length + ')';
        box.appendChild(h);
        // A few at most; the rest are a question away.
        for (const ev of evts.slice(0, 4)) {
          const row = document.createElement('div');
          row.className = 'evt';
          const b = document.createElement('b');
          b.textContent = ev.title;
          row.appendChild(b);
          if (ev.who && schoolIds.length > 1) {
            const who = document.createElement('span');
            who.className = 'who';
            who.textContent = ev.who;
            row.appendChild(who);
          }
          box.appendChild(row);
        }
        if (evts.length > 4) {
          const more = document.createElement('div');
          more.className = 'evt';
          more.textContent = '+ ' + (evts.length - 4) + ' more';
          box.appendChild(more);
        }
        day.appendChild(box);
      }

      card.appendChild(day);
    });

    box.appendChild(card);
  }

  // ---------------------------------------------------------------- alerts

  /**
   * One line saying a new version is downloaded and waiting.
   *
   * Only ever shown when the automatic reload below was held back because a
   * question had already been asked. The new files are on the phone either
   * way; the choice being offered is whether to take them now or on the next
   * open, and "Later" is a real answer - the update is not going anywhere.
   *
   * Built from real nodes rather than assembled markup, like every other
   * piece of text the app puts on screen.
   */
  function showUpdateBar() {
    const box = el('updatebar');
    if (!box || !box.hidden) return;        // already up; do not stack
    box.innerHTML = '';

    const msg = document.createElement('span');
    msg.textContent = 'A newer version is ready.';

    const now = document.createElement('button');
    now.type = 'button';
    now.textContent = 'Reload now';
    now.addEventListener('click', () => location.reload());

    const later = document.createElement('button');
    later.type = 'button';
    later.textContent = 'Later';
    later.addEventListener('click', () => { box.hidden = true; });

    box.appendChild(msg);
    box.appendChild(now);
    box.appendChild(later);
    box.hidden = false;
  }

  /**
   * Said at the top of the screen, not only in Settings: "School is open"
   * means less when nobody could ask, and a parent should know which it is.
   */
  function renderUnchecked() {
    // A district read from its own feed is kept on the phone. When it could
    // not be read again in time, the old copy is still worth having, as long
    // as it says how old it is.
    if (packAge(PACK) > PACK_MAX_AGE_DAYS) {
      const old = document.createElement('p');
      old.className = 'unchecked';
      old.textContent = 'This is ' + districtName() + '’s calendar as it was on ' +
        new Date(PACK.generatedAt).toLocaleDateString('en-US', { month: 'long', day: 'numeric', year: 'numeric' }) +
        '. I couldn’t get a newer copy, so a date may have changed since.';
      alertsBox.appendChild(old);
    }
    if (blind()) {
      const dark = document.createElement('p');
      dark.className = 'unchecked';
      dark.textContent = 'Schoolo can’t see emergency closings for these schools. On a bad-weather day, check ';
      const a = document.createElement('a');
      a.href = blind().url;
      a.target = '_blank';
      a.rel = 'noopener';
      a.textContent = blind().where;
      dark.appendChild(a);
      dark.appendChild(document.createTextNode('.'));
      alertsBox.appendChild(dark);
      return;
    }
    if (alertStatus.state !== 'blocked' && alertStatus.state !== 'partial') return;
    const p = document.createElement('p');
    p.className = 'unchecked';
    p.setAttribute('role', 'status');
    const when = lastChecked ? ' Last checked ' + lastChecked.toLocaleString('en-US',
      { weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' }) + '.' : '';
    p.textContent = (alertStatus.state === 'partial'
      ? 'Couldn’t check every school for new closings.' : 'Couldn’t check for new closings.') + when +
      ' On a bad-weather day, check with the district.';
    alertsBox.appendChild(p);
  }

  /** The announcements that are on the screen now: today's and later. */
  function activeAlerts() {
    const today = E.isoOf(E.todayIn(PACK.district.timeZone));
    const merged = E.AlertParser.merge(packAlerts().concat(liveAlerts));
    const active = merged
      .filter((a) => a.date >= today)
      .filter((a) => !a.schoolId || schoolIds.indexOf(a.schoolId) >= 0)
      // "Schools are open" is only news when they were going to be closed.
      .filter((a) => a.kind !== 'open' || a.was)
      .sort((a, b) => a.date.localeCompare(b.date));

    // A post with no day in it is held against two days. Show it once.
    const read = [];
    return active.filter((a) => {
      if (a.kind !== 'check') return true;
      if (read.indexOf(a.text) >= 0) return false;
      read.push(a.text);
      return true;
    });
  }

  function renderAlerts() {
    alertsBox.innerHTML = '';
    renderUnchecked();
    for (const a of activeAlerts()) {
      const d = document.createElement('div');
      d.className = 'alert ' + (a.kind === 'closed' ? 'closed' : a.kind === 'delayed_opening' || a.kind === 'check' ? 'delay' : 'early');
      // Name the school when the closure is only that school's, so nobody
      // reads a one-building closure as a district snow day.
      const who = a.schoolId ? (schoolById(a.schoolId) || {}).shortName : null;
      const head = (a.kind === 'closed' ? (who ? who + ' closed' : 'Schools closed')
                 : a.kind === 'delayed_opening' ? (who ? who + ' opening late' : 'Delayed opening')
                 : a.kind === 'check' ? (who ? who + ': please read this' : 'Please read this announcement')
                 : a.kind === 'open' ? (who ? who + ' open after all' : 'Schools open after all')
                 : (who ? who + ' early dismissal' : 'Early dismissal'));
      const when = E.friendlyDay(a.date, PACK.district.timeZone);
      d.innerHTML =
        '<h2>' + esc(a.kind === 'check' ? head : head + ' ' + when) + '</h2>' +
        '<p>' + esc(a.text) + '</p>' +
        (a.postedAt ? '<time>' + esc(new Date(a.postedAt).toLocaleString('en-US',
          { weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' })) + '</time>' : '');
      alertsBox.appendChild(d);
    }
  }

  /**
   * Reads the district's public live feed, plus the saved school's own feed.
   * This is the only network call the app makes. It is blocked when the page
   * is opened straight off disk (file://) or inside a sandboxed frame, so a
   * failure is reported plainly rather than left to look like "no closings".
   */
  // Two checks can be on their way at once: one from opening the app, one from
  // coming back to it. Each takes a number as it sets out, and a feed that
  // comes in after a later reading of the same feed is thrown away. Feed by
  // feed: a later check that could not reach the district has not replaced
  // what an earlier one was told.
  let checksSent = 0, checkSettled = 0;
  const feedTaken = {};

  async function checkAlerts() {
    loadClosings();
    const mine = ++checksSent;
    const key = closingsKey;
    const urls = [];
    if (PACK.alertFeedUrl) urls.push([PACK.alertFeedUrl, '']);
    // One feed per child's school, so a closure at either one is seen.
    for (const id of schoolIds) {
      if (PACK.schoolFeedUrls && PACK.schoolFeedUrls[id]) {
        urls.push([PACK.schoolFeedUrls[id], id]);
      }
    }
    if (!urls.length) {
      // Nothing to ask. Left as it was, Settings said "Checking" for ever.
      alertStatus = { state: 'none', at: null, note: '' };
      renderSettings();
      return;
    }

    alertStatus = { state: 'checking', at: null, note: '' };
    const parser = new E.AlertParser(RULES, PACK.district.timeZone, PACK);
    const read = [];

    // The same response answers both questions, so the feed is read once.
    // Closings come out of it as alerts; everything else - the board meeting
    // that moved, the concert, the deadline - comes out as an announcement,
    // minus whatever already became an alert.
    await Promise.all(urls.map(async ([url, sid]) => {
      // One bar of signal can leave a request hanging for minutes, with
      // "School is open" on the screen the whole time.
      const stop = window.AbortController ? new AbortController() : null;
      const timer = stop ? setTimeout(() => stop.abort(), 20000) : 0;
      try {
        const res = await fetch(url, { cache: 'no-store', signal: stop ? stop.signal : undefined });
        if (!res.ok) throw new Error('HTTP ' + res.status);
        const json = await res.json();
        // A sign-in page or an error can arrive as perfectly good JSON.
        if (!json || !Array.isArray(json.live_feeds)) throw new Error('not a feed');
        read.push({ sid: sid, json: json });
      } catch (e) {
        read.push({ sid: sid, json: null });         // and try the next feed
      } finally { clearTimeout(timer); }
    }));
    if (key !== closingsKey) return;                 // the district changed meanwhile

    // Put together only now, over what the screen shows now. What it showed
    // when this check set out may be a closing short.
    const saved = liveAlerts, before = liveNews;
    const known = saved.concat(packAlerts().filter((a) => !saved.some((s) => s.id === a.id)));
    const from = (sid) => known.filter((a) => (a.schoolId || '') === sid);
    const ok = read.some((x) => x.json), missed = read.some((x) => !x.json);
    // This check has nothing to say about a school it did not read: one ticked
    // since it set out, or one that is not ticked now and may be again.
    const other = (a) => a.schoolId && !read.some((x) => x.sid === a.schoolId);
    let found = saved.filter(other), news = before.filter(other);
    for (const x of read) {
      if (!x.json || mine < (feedTaken[key + '|' + x.sid] || 0)) {
        // One that cannot be reached, or has been read since, keeps what it
        // gave last time.
        found = found.concat(from(x.sid));
        news = news.concat(before.filter((n) => (n.schoolId || '') === x.sid));
        continue;
      }
      feedTaken[key + '|' + x.sid] = mine;
      const alerts = parser.fromFeed(x.json, x.sid);
      // The closing's own post now says open, or it was taken down for one
      // that does. Whoever saw the closing should see that.
      for (const a of alerts) {
        if (a.kind !== 'open' || a.was) continue;
        const old = from(x.sid).filter((o) => o.date === a.date);
        const same = old.find((o) => o.kind === 'open' && o.was), shut = old.find((o) => o.kind !== 'open' && o.kind !== 'check');
        if (same) { a.was = same.was; a.wasText = same.wasText; } else if (shut) { a.was = shut.kind; a.wasText = shut.text; }
      }
      found = found.concat(alerts, parser.stillStanding(from(x.sid), x.json));
      // An alert id is the post id, then the kind, then the date. A post
      // that only says school is on as usual stays with the announcements.
      const fromPosts = alerts.filter((a) => a.kind !== 'open' || a.was)
        .map((a) => String(a.id).split('-')[0]);
      news = news.concat(parser.announcementsFromFeed(x.json, x.sid, fromPosts));
    }

    if (ok) {
      liveAlerts = found;
      liveNews = news;
      try { store.set('news', JSON.stringify(news.slice(0, 20))); } catch (e) { /* ignore */ }
    }
    // How the checking is going is for the latest check to say.
    if (mine >= checkSettled) {
      checkSettled = mine;
      if (!ok) {
        alertStatus = {
          state: 'blocked', at: new Date(),
          note: location.protocol === 'file:'
            ? 'Opened straight from a file, which browsers stop from going online. Everything already in the app still works.'
            : 'This copy cannot reach the district for live updates, so closings announced since the last check will not appear here. Everything else works, including the calendar and hours. Always check ParentSquare on a bad-weather morning.'
        };
      } else if (missed) {
        alertStatus = { state: 'partial', at: new Date(),
          note: 'One of the announcement feeds could not be read, so a closing at one school may be missing here.' };
      } else {
        lastChecked = new Date();
        alertStatus = { state: 'ok', at: lastChecked, note: '' };
      }
    }
    if (ok) saveClosings();
    renderAlerts();
    // A newly found closing changes today's headline, not just the banner.
    renderGlance();
    renderSettings();
  }

  /**
   * Loads the staff list for each saved school.
   *
   * Whatever is already in the phone is adopted at once and synchronously, so
   * a question asked a second after opening the app is answered from the
   * roster rather than told to wait. Only then does it go to the network, and
   * only for a school whose copy is missing or more than a week old.
   *
   * Nothing awaits this and nothing depends on it: a staff question that
   * arrives before the first load finishes says so plainly, and the one after
   * it works. The calendar, the hours and the closings never touch this path.
   */
  let staffAsked = 0;

  async function loadStaff() {
    const mine = ++staffAsked;
    if (!window.StaffDirectory) return;
    if (PACK.handMade) { liveStaff = []; return; }        // no directory to read
    const schools = schoolIds.map(schoolById).filter(Boolean);

    liveStaff = StaffDirectory.cached(schools);
    if (liveStaff.length) renderGlance();

    const haveOrgIds = schools.some((s) => s.orgId);
    let rows = [];
    if (haveOrgIds) {
      for (const s of schools) {
        try { rows = rows.concat(await StaffDirectory.load(s)); } catch (e) { /* next school */ }
      }
    } else if (PACK.district && PACK.district.orgId) {
      // A district built in the app knows its own number but not its
      // schools'. Some districts keep one directory at district level.
      try { rows = await StaffDirectory.loadDistrictWide(PACK.district.orgId); } catch (e) { /* none */ }
    }
    // Not over the list of a school picked since.
    if (rows.length && mine === staffAsked) liveStaff = rows;
  }

  // ---------------------------------------------------------------- settings

  /**
   * Builds the school checklist into a container. Used by both the welcome
   * screen and Settings, so there is one list to keep right rather than two.
   */
  function buildPicker(container, idPrefix, onChange) {
    // Rebuilt from scratch, because changing district changes the schools.
    // This used to bail out if anything was already drawn, which left the
    // previous district's school list on screen under the new district's
    // name - a parent would have ticked a school in another state.
    container.textContent = '';
    if (!(PACK.schools || []).length) {
      const p = document.createElement('p');
      p.className = 'pr-note';
      p.textContent = districtName() + ' doesn’t list its schools separately, so everything here is for the whole district.';
      container.appendChild(p);
      return;
    }

    // The three levels every district has, first and in the order a parent
    // thinks of them; then whatever else this district happens to run, in
    // its own words; then anything the level of which we could not work out,
    // which for a district read live is most of them. Nothing is dropped for
    // not fitting a category - a school missing from this list is a school a
    // parent cannot pick.
    const levels = [];
    for (const l of ['elementary', 'middle', 'high']) levels.push(l);
    for (const s of (PACK.schools || [])) {
      if (s.level && levels.indexOf(s.level) < 0) levels.push(s.level);
    }
    levels.push('');

    const districtLabels = (PACK.district && PACK.district.levelLabels) || null;
    for (const lvl of levels) {
      const group = (PACK.schools || []).filter((s) => (s.level || '') === lvl)
        .sort((a, b) => a.name.localeCompare(b.name));
      if (!group.length) continue;
      const g = document.createElement('div');
      g.className = 'grp';
      g.textContent = lvl ? E.levelLabel(lvl, districtLabels)
                          : (levels.some((l) => l && (PACK.schools || []).some((s) => s.level === l))
                             ? 'Other schools' : 'Schools');
      container.appendChild(g);
      for (const s of group) {
        const lab = document.createElement('label');
        const cb = document.createElement('input');
        cb.type = 'checkbox';
        cb.value = s.id;
        cb.id = idPrefix + s.id;
        cb.addEventListener('change', () => {
          if (cb.checked) { if (schoolIds.indexOf(s.id) < 0) schoolIds.push(s.id); }
          else { schoolIds = schoolIds.filter((x) => x !== s.id); }
          saveSchools();
          syncPickers();
          if (onChange) onChange();
        });
        lab.appendChild(cb);
        lab.appendChild(document.createTextNode(s.name));
        container.appendChild(lab);
      }
    }
  }

  /** Keeps both copies of the list ticked the same way. */
  function syncPickers() {
    for (const id of ['schoolpicker', 'welcome-picker']) {
      const c = el(id);
      if (!c) continue;
      for (const cb of c.querySelectorAll('input[type=checkbox]')) {
        cb.checked = schoolIds.indexOf(cb.value) >= 0;
      }
    }
    const done = el('welcome-done');
    if (done) {
      // Some districts publish no separate list of schools. There is nothing
      // to tick, so nothing should wait for a tick.
      const none = !(PACK.schools || []).length;
      done.disabled = schoolIds.length === 0 && !none;
      done.textContent = none ? 'Continue' : schoolIds.length === 0
        ? 'Pick at least one school'
        : (schoolIds.length === 1 ? 'Done' : `Done — ${schoolIds.length} schools`);
    }
  }

  function renderSettings() {
    buildPicker(el('schoolpicker'), 'sch-', () => { applySchool(); checkAlerts(); loadStaff(); });
    syncPickers();

    renderBranding();

    const dstat = el('districtstat');
    if (dstat) {
      dstat.textContent = '';
      const line = document.createElement('span');
      line.textContent = districtName();
      dstat.appendChild(line);
      const what = document.createElement('span');
      // Said plainly, because the difference is real and a parent who does
      // not know it will think the app is broken when it cannot find their
      // district's dress code.
      what.textContent = PACK.handMade
        ? 'Calendar, school hours, office numbers and common questions, typed in from the district’s own pages and last checked ' +
          E.fromISO(PACK.checkedOn).toLocaleDateString('en-US', { month: 'long', day: 'numeric', year: 'numeric', timeZone: 'UTC' }) + '. Emergency closings can’t be seen here.'
        : hasPages()
        ? 'Calendar, closings, school hours, office numbers and the district’s pages.'
        : 'Calendar and closings, read from this district’s own feed. Its pages — policies, hours, office numbers — have not been collected, so questions about those go unanswered. A closing at only one school may not show here, so check with the school too.';
      dstat.appendChild(what);
    }

    const stat = el('alertstat');
    const help = el('alerthelp');
    if (alertStatus.state === 'none') {
      stat.innerHTML = '<span>Not available for ' + esc(districtName()) + '</span>';
      help.textContent = blind() ? 'Emergency closings are ' + blind().how + '. On a bad-weather day, check ' + blind().where + '.'
        : 'This district has no announcement feed that Schoolo can read. On a bad-weather day, check with the district.';
    } else if (alertStatus.state === 'partial') {
      stat.innerHTML = '<span>Checked some of the feeds</span>';
      help.textContent = alertStatus.note;
    } else if (alertStatus.state === 'ok') {
      const n = activeAlerts().length;
      stat.innerHTML = '<span>Checked ' +
        esc(alertStatus.at.toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit' })) +
        ' — ' + (n ? n + (n === 1 ? ' announcement' : ' announcements') + ' showing' : 'no closings announced') + '</span>';
      help.textContent = 'The district posts weather closings the afternoon before. Reopen the app to check again.';
    } else if (alertStatus.state === 'blocked') {
      stat.innerHTML = '<span>Live checks unavailable</span>';
      help.textContent = alertStatus.note;
    } else {
      stat.innerHTML = '<span>Checking…</span>';
      help.textContent = '';
    }

    const built = PACK.generatedAt ? new Date(PACK.generatedAt) : null;
    el('packstat').innerHTML =
      '<span>' + (PACK.schools || []).length + ' schools · ' +
      (PACK.calendar || []).length + ' calendar entries' +
      (PACK.handMade ? '' : ' · ' + (PACK.facts || []).length + ' pages') + '</span>' +
      (packNotSaved ? '<span>This browser is out of space, so this district’s calendar could not be kept for when there is no signal.</span>' : '') +
      (built ? '<span>Information built ' + esc(built.toLocaleDateString('en-US',
        { month: 'short', day: 'numeric', year: 'numeric' })) + '</span>' : '') +
      '<span>Unofficial. For same-day closings, ' + (PACK.handMade ? 'the district’s website and calls' : 'ParentSquare and the district website') + ' are the authority.</span>';
  }

  function applySchool() {
    const names = schoolIds.map(schoolById).filter(Boolean).map((s) => s.shortName);
    // The district leads, because the app's name no longer carries it and
    // somebody glancing at this needs to know whose calendar they are reading.
    const where = districtShort();
    const scope = names.length ? names.join(' · ') : districtName();
    el('scopeline').textContent =
      (names.length && where && where !== 'the district') ? where + ' · ' + scope : scope;

    // Once the glance card is answering today's question, the "here is what
    // this app does" paragraph is just pushing the suggestions off screen.
    const intro = el('intro');
    if (intro) intro.hidden = names.length > 0;

    renderAlerts();
    renderGlance();
  }

  // ---------------------------------------------------------------- chips

  // Offered to someone who has not asked anything yet, so they can see what
  // the app is for. The second list is only offered where the district's
  // pages have been read: suggesting "how do I report my child absent" to
  // someone the app cannot answer that for is a small cruelty.
  const SUGGESTIONS_CALENDAR = [
    'Is there school tomorrow?',
    'When is the next early dismissal?',
    'When is spring break?',
    "What's on the calendar next week?"
  ];
  const SUGGESTIONS_PAGES = [
    'What time does school start?',
    'How do I report my child absent?'
  ];

  function renderChips() {
    const box = el('chips');
    if (!box) return;
    // Rebuilt, not added to: changing district changes what can be asked.
    box.textContent = '';
    const list = hasPages()
      ? SUGGESTIONS_CALENDAR.slice(0, 2).concat(SUGGESTIONS_PAGES, SUGGESTIONS_CALENDAR.slice(2))
      : SUGGESTIONS_CALENDAR;
    for (const s of list) {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 'chip';
      b.innerHTML =
        '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" ' +
        'stroke-width="2" stroke-linecap="round" aria-hidden="true"><path d="M9 18l6-6-6-6"/></svg>' +
        esc(s);
      b.addEventListener('click', () => ask(s));
      box.appendChild(b);
    }
  }

  // ---------------------------------------------------------------- wiring

  function autosize() {
    const t = el('ask');
    t.style.height = 'auto';
    t.style.height = Math.min(t.scrollHeight, 120) + 'px';
  }

  el('composer').addEventListener('submit', (e) => {
    e.preventDefault();
    ask(el('ask').value);
  });

  el('ask').addEventListener('input', autosize);
  el('ask').addEventListener('keydown', (e) => {
    // Enter sends; Shift+Enter makes a new line.
    if (e.key === 'Enter' && !e.shiftKey) {
      e.preventDefault();
      ask(el('ask').value);
    }
  });

  el('settings-btn').addEventListener('click', () => {
    renderSettings();
    el('sheet').showModal();
  });

  // The phone's Back button should go back a screen, not out of the app. Each
  // screen opened from the summary leaves a step behind it to come back to.
  // Where a page may not do that, the buttons still work on their own.
  function stepInto(name) {
    try {
      const at = history.state || {};
      if (at.screen === name) return;
      history.pushState({ screen: name, depth: (at.depth || 0) + 1 }, '');
    } catch (e) { /* Back will leave the app, as it used to */ }
  }

  function stepBack(name) {
    try { if ((history.state || {}).screen === name) history.back(); } catch (e) { /* ignore */ }
  }

  /** All the way out to the summary, however many screens in. */
  function stepHome() {
    try { if ((history.state || {}).depth) history.go(-history.state.depth); } catch (e) { /* ignore */ }
  }

  window.addEventListener('popstate', (e) => {
    const to = (e.state || {}).screen || '';
    if (to === 'practice') {
      if (el('practice-view').hidden || el('practice-decks').hidden) showPractice();
      return;
    }
    if (to === 'calendar') {
      if (el('calendar-view').hidden) showCalendar();
      return;
    }
    if (to === 'deck') return;                    // forward again: stay put
    keepDistrict();
    hideCalendar();
    hidePractice();
  });

  /** Clears the questions and brings today's summary back. */
  function goHome() {
    lastContext = {};   // a cleared thread starts a fresh conversation
    for (const n of wrap.querySelectorAll('.q, .a, .ans-school')) n.remove();
    for (const id of ['glance', 'ways', 'intro', 'chips', 'try-label', 'disclaimer']) {
      const n = el(id);
      if (n) n.hidden = (id === 'intro') ? schoolIds.length > 0 : false;
    }
    renderGlance();
    thread.scrollTop = 0;
  }

  el('home-btn').addEventListener('click', () => {
    const w = el('welcome');
    if (w && !w.hidden && !mayKeep()) return;     // nothing chosen yet to go home to
    keepDistrict();
    hideCalendar();
    hidePractice();
    goHome();
    stepHome();
  });

  // ---------------------------------------------------------------- month

  // Browsing and asking answer different moods: a question is for someone who
  // has one, a month is for someone deciding whether to book something on the
  // 14th. Only days that are not a normal full day are marked - a calendar
  // where every square is coloured tells you nothing.

  const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July',
                  'August', 'September', 'October', 'November', 'December'];

  let calMonth = null;    // the first of the month on screen
  let calPicked = null;   // the day whose detail is open, if any

  function dotClass(info) {
    const kind = info.kind;
    return E.inSession(info) ? 'ask'
         : kind === 'closed' ? 'closed'
         : kind === 'early_dismissal' ? 'early'
         : kind === 'delayed_opening' ? 'late'
         : kind === 'check' || kind === 'unknown' ? kind : '';
  }

  function renderCalendar() {
    const eng = engine();
    const grid = el('cal-grid');
    if (!eng || !grid) return;
    if (!calMonth) calMonth = E.anchor(eng.today().getUTCFullYear(),
                                       eng.today().getUTCMonth() + 1, 1);

    el('cal-title').textContent = MONTHS[calMonth.getUTCMonth()] + ' ' + calMonth.getUTCFullYear();
    grid.innerHTML = '';

    const names = schoolIds.map(schoolById).filter(Boolean).map((s) => s.shortName);
    el('cal-for').textContent = names.length ? names.join(' · ')
      : districtName() + ', the days that are the same at every school';
    const todayKey = E.isoOf(eng.today());
    if (el('cal-ask')) el('cal-ask').hidden = !(PACK.calendar || []).some((e) => e.say);
    const daysInMonth = new Date(Date.UTC(calMonth.getUTCFullYear(),
                                          calMonth.getUTCMonth() + 1, 0)).getUTCDate();

    // Pad so the 1st lands under its own weekday.
    for (let i = 0; i < calMonth.getUTCDay(); i++) {
      const blank = document.createElement('div');
      blank.className = 'cal-cell blank';
      grid.appendChild(blank);
    }

    for (let d = 1; d <= daysInMonth; d++) {
      const date = E.anchor(calMonth.getUTCFullYear(), calMonth.getUTCMonth() + 1, d);
      const key = E.isoOf(date);
      const all = dayForAll(eng, date);
      const info = all.worst;

      const cell = document.createElement('button');
      cell.type = 'button';
      cell.className = 'cal-cell'
        + (info.kind === 'weekend' ? ' weekend' : '')
        + (key === todayKey ? ' today' : '')
        + (key === calPicked ? ' picked' : '');
      cell.setAttribute('aria-label',
        E.dateLong(date) + ', ' + (all.differ ? eachSchool(all) : E.dayLabel(info)) +
        (E.inSession(info) ? ', ' + info.entry.say : info.reason ? ', ' + info.reason : ''));

      const num = document.createElement('span');
      num.className = 'cal-num';
      num.textContent = String(d);
      cell.appendChild(num);

      const dot = document.createElement('i');
      dot.className = 'cal-dot ' + dotClass(info);
      cell.appendChild(dot);

      cell.addEventListener('click', () => {
        calPicked = (calPicked === key) ? null : key;
        renderCalendar();
      });
      grid.appendChild(cell);
    }

    renderCalendarDetail(eng);
  }

  /** "Lincoln: Early dismissal. Edison High: Normal full day." */
  function eachSchool(all) {
    return all.infos.map((x) => x.school.shortName + ': ' + E.dayLabel(x.info) + '.').join(' ');
  }

  function renderCalendarDetail(eng) {
    const box = el('cal-detail');
    if (!box) return;
    box.innerHTML = '';
    if (!calPicked) return;

    const date = E.fromISO(calPicked);
    if (!date) return;
    const all = dayForAll(eng, date);
    const info = all.worst;

    // What is on at any of their schools, once each, with the names of the
    // schools it is on at when that is not everybody's.
    const entries = [];
    for (const x of all.infos) {
      for (const e of eng.entriesOn(date, x.school)) {
        let row = entries.find((r) => r.title === e.title && r.district === (e.scope === 'district'));
        if (!row) entries.push(row = { title: e.title, district: e.scope === 'district', at: [] });
        if (x.school && !row.district && row.at.indexOf(x.school.shortName) < 0) row.at.push(x.school.shortName);
      }
    }

    const card = document.createElement('div');
    card.className = 'cal-detail';

    const h = document.createElement('h3');
    h.textContent = E.dateLong(date);
    card.appendChild(h);

    const k = document.createElement('p');
    k.className = 'kind';
    k.textContent = all.differ ? eachSchool(all) : E.dayLabel(info);
    card.appendChild(k);

    if (all.some) {
      const p = document.createElement('p');
      p.className = 'none';
      p.textContent = all.some;
      card.appendChild(p);
    }

    // A closing that was announced is not on the calendar, and is why.
    if (info.alert) {
      const p = document.createElement('p');
      p.className = 'none';
      p.textContent = info.reason || 'From an announcement.';
      card.appendChild(p);
    } else if (all.infos.some((x) => E.inSession(x.info))) {
      const p = document.createElement('p');
      p.className = 'none';
      p.textContent = all.infos.find((x) => E.inSession(x.info)).info.entry.say;
      card.appendChild(p);
    } else if (!entries.length && !all.some) {
      const p = document.createElement('p');
      p.className = 'none';
      p.textContent = 'Nothing on the calendar for this day.';
      card.appendChild(p);
    }
    if (entries.length) {
      const ul = document.createElement('ul');
      for (const e of entries) {
        const li = document.createElement('li');
        li.textContent = e.title + (e.at.length && all.infos.length > 1 ? ' (' + e.at.join(', ') + ')' : '');
        ul.appendChild(li);
      }
      card.appendChild(ul);
    }
    box.appendChild(card);
  }

  function showCalendar() {
    const eng = engine();
    if (eng && !eng.publishesSchoolSchedule) {
      // Nothing to browse, so say why rather than showing an empty month.
      answerFromRules('what is on the calendar');
      return;
    }
    calPicked = null;
    hidePractice();
    el('thread').hidden = true;
    el('composer').hidden = true;
    el('calendar-view').hidden = false;
    renderCalendar();
    refreshCalendarExport();
    el('calendar-view').scrollTop = 0;
    stepInto('calendar');
  }

  /**
   * The offer to put the dates in the phone's own calendar, which is this
   * website's version of the iPhone app's night-before reminders.
   *
   * Hidden rather than disabled when there is nothing to export: a district
   * that publishes no school schedule would otherwise get a button that
   * hands over an empty file.
   */
  function refreshCalendarExport() {
    const box = el('cal-export');
    if (!box) return;
    if (!window.SchoolCal || !PACK) { box.hidden = true; return; }

    const n = SchoolCal.count(PACK, { schoolIds: schoolIds });
    box.hidden = n === 0;
    if (n === 0) return;

    const note = el('cal-ics-note');
    if (note) {
      note.textContent = n + (n === 1 ? ' day' : ' days') +
        ', each with a reminder the evening before. Opens in the calendar ' +
        'app you already have, so the reminding happens even if you never ' +
        'open this page again.';
    }
  }

  function exportCalendarFile() {
    if (!window.SchoolCal || !PACK) return;
    const text = SchoolCal.build(PACK, { schoolIds: schoolIds });
    SchoolCal.download(text, SchoolCal.filename(PACK));
  }

  function hideCalendar() {
    const v = el('calendar-view');
    if (!v || v.hidden) return;
    v.hidden = true;
    el('thread').hidden = false;
    el('composer').hidden = false;
  }

  function shiftMonth(by) {
    if (!calMonth) return;
    calMonth = E.anchor(calMonth.getUTCFullYear(), calMonth.getUTCMonth() + 1 + by, 1);
    calPicked = null;
    renderCalendar();
  }

  // -------------------------------------------------------------- practice

  // Three states in one section: the decks, making one, studying one. The
  // logic lives in practice.js, shared rule-for-rule with the iPhone app.

  let decks = (window.Practice ? Practice.load() : []);
  let studyDeck = null;     // the deck being studied
  let studyQueue = [];      // today's cards, hardest first
  let studyDone = 0;

  /**
   * Saves the decks, and says so when the browser would not. Full storage or
   * a private window used to lose a week of answers without a word.
   */
  function saveDecks() {
    const ok = Practice.save(decks);
    const warn = el('practice-warn');
    if (!warn) return ok;
    warn.hidden = ok;
    warn.textContent = ok ? '' : 'This browser couldn’t save your decks, so they will be gone when you close the app. ' +
      'It may be out of space, or this may be a private window.';
    return ok;
  }

  /** Shows a new deck where it landed, and says that it did. */
  function deckAdded(deck) {
    renderDecks();
    refreshPracticeCard();
    showPracticePane('decks');
    const said = el('practice-said');
    if (said) {
      said.hidden = false;
      said.textContent = 'Added “' + deck.name + '” to your decks. Tap it to start.';
      el('practice-view').scrollTop = 0;
    }
  }

  function practiceDue() {
    return decks.reduce((n, d) => n + Practice.dueCards(d).length, 0);
  }

  /** Keeps the home card honest about what is waiting. */
  function refreshPracticeCard() {
    const sub = el('practice-sub');
    const badge = el('practice-badge');
    if (!sub || !badge) return;
    if (!decks.length) {
      // Since 1.3 there is something to practise without writing anything
      // first, and the card is the only place that gets said.
      sub.textContent = Practice.packs().length
        ? 'Your notes, or a set already written'
        : 'Turn your notes into questions';
      badge.hidden = true;
      return;
    }
    const due = practiceDue();
    sub.textContent = due ? (due + ' card' + (due === 1 ? '' : 's') + ' waiting')
                          : 'Nothing due - come back tomorrow';
    badge.hidden = due === 0;
    badge.textContent = String(due);
  }

  function showPracticePane(which) {
    for (const id of ['practice-decks', 'practice-new', 'practice-study']) {
      const n = el(id);
      if (n) n.hidden = (id !== 'practice-' + which);
    }
    const said = el('practice-said');
    if (said) said.hidden = true;
    if (which !== 'decks') stepInto('deck'); else stepBack('deck');
  }

  function showPractice() {
    el('thread').hidden = true;
    el('composer').hidden = true;
    hideCalendar();
    el('practice-view').hidden = false;
    renderDecks();
    stepInto('practice');
    showPracticePane('decks');
    el('practice-view').scrollTop = 0;
  }

  function hidePractice() {
    const v = el('practice-view');
    if (!v || v.hidden) return;
    v.hidden = true;
    el('thread').hidden = false;
    el('composer').hidden = false;
    refreshPracticeCard();
  }

  function renderDecks() {
    const list = el('deck-list');
    if (!list) return;
    list.innerHTML = '';
    el('practice-empty').hidden = decks.length > 0;

    decks.forEach((d) => {
      const due = Practice.dueCards(d).length;
      const row = document.createElement('button');
      row.className = 'deck';
      row.type = 'button';

      const text = document.createElement('span');
      text.className = 'deck-text';
      const name = document.createElement('b');
      name.textContent = d.name;
      const sub = document.createElement('small');
      sub.textContent = d.cards.length + ' cards · ' + Practice.learned(d) + ' learned'
                      + (due ? ' · ' + due + ' due' : '');
      text.appendChild(name);
      text.appendChild(sub);
      row.appendChild(text);

      const del = document.createElement('button');
      del.type = 'button';
      del.className = 'deck-del';
      del.textContent = '×';
      del.title = 'Delete this deck';
      del.setAttribute('aria-label', 'Delete ' + d.name);
      del.addEventListener('click', () => {
        if (!window.confirm('Delete "' + d.name + '"? This cannot be undone.')) return;
        decks = decks.filter((x) => x.id !== d.id);
        saveDecks();
        const said = el('practice-said');
        if (said) said.hidden = true;
        renderDecks();
      });

      row.addEventListener('click', () => startStudy(d));
      const both = document.createElement('div');
      both.className = 'deck-row';
      both.appendChild(row);
      both.appendChild(del);
      list.appendChild(both);
    });

    renderLessonMaker();
    renderPacks();
  }

  /**
   * The ready-made sets, under the decks somebody has made themselves.
   *
   * A set already taken stays listed but disabled rather than disappearing:
   * vanishing rows make a person wonder whether they imagined it, and the
   * greyed row is also the answer to "did I already add this?".
   */
  function renderPacks() {
    const box = el('pack-offer');
    const list = el('pack-list');
    if (!box || !list) return;

    const available = Practice.packs();
    box.hidden = available.length === 0;
    if (!available.length) return;

    list.innerHTML = '';
    available.forEach((p) => {
      const taken = decks.some((d) => d.packId === p.id);

      const row = document.createElement('button');
      row.className = 'deck';
      row.type = 'button';
      if (taken) row.disabled = true;

      const text = document.createElement('span');
      text.className = 'deck-text';

      const tag = document.createElement('span');
      tag.className = 'deck-tag';
      tag.textContent = p.subject + (taken ? ' · added' : '');

      const name = document.createElement('b');
      name.textContent = p.name;

      const sub = document.createElement('small');
      sub.textContent = p.cards.length + ' cards · ' + p.note;

      text.appendChild(tag);
      text.appendChild(name);
      text.appendChild(sub);
      row.appendChild(text);

      row.addEventListener('click', () => {
        if (taken) return;
        const deck = Practice.deckFromPack(p);
        decks.push(deck);
        saveDecks();
        deckAdded(deck);
      });

      list.appendChild(row);
    });
  }

  // ---- name a topic and a grade

  // Remembered between visits, because a child is in one grade all year and
  // picking it every single time would be a small daily annoyance.
  const LESSON_GRADE_KEY = 'lessonGrade';

  function lessonGrade() {
    const saved = parseInt(store.get(LESSON_GRADE_KEY, ''), 10);
    const allowed = window.Lessons ? Lessons.grades() : [];
    if (allowed.indexOf(saved) !== -1) return saved;
    return allowed.length ? allowed[Math.floor(allowed.length / 2)] : 5;
  }

  function renderLessonMaker() {
    const box = el('lesson-offer');
    const field = el('lesson-topic');
    const grade = el('lesson-grade');
    if (!box || !field || !grade || !window.Lessons) return;

    const grades = Lessons.grades();
    box.hidden = Lessons.all().length === 0;
    if (box.hidden) return;

    if (!grade.options.length) {
      grades.forEach((g) => {
        const o = document.createElement('option');
        o.value = String(g);
        o.textContent = 'Grade ' + g;
        grade.appendChild(o);
      });
      grade.value = String(lessonGrade());
      grade.addEventListener('change', () => {
        store.set(LESSON_GRADE_KEY, grade.value);
        renderLessonMatches();
      });
      field.addEventListener('input', renderLessonMatches);
    }
    renderLessonMatches();
  }

  function renderLessonMatches() {
    const list = el('lesson-matches');
    const note = el('lesson-note');
    const field = el('lesson-topic');
    const grade = parseInt(el('lesson-grade').value, 10);
    if (!list) return;

    const typed = field.value.trim();
    const found = Lessons.search(typed, grade);
    list.innerHTML = '';

    if (!found.length) {
      const others = typed ? Lessons.gradesFor(typed) : [];
      note.textContent = !typed ? ''
        : others.length
          ? '"' + typed + '" is here for ' + (others.length === 1 ? 'grade ' : 'grades ') + others.join(', ') +
            '. Change the grade to see it.'
          : 'There is no set on "' + typed + '" yet. Try a simpler word, or write your own notes above.';
      return;
    }

    note.textContent = typed
      ? ''
      : 'Anything in grade ' + grade + '. Start typing to narrow it down.';

    // Showing everything when the box is empty would bury the rest of the
    // screen, so an untyped list is capped.
    const shown = typed ? found : found.slice(0, 4);

    shown.forEach((t) => {
      const row = document.createElement('button');
      row.className = 'deck';
      row.type = 'button';

      const text = document.createElement('span');
      text.className = 'deck-text';

      const tag = document.createElement('span');
      tag.className = 'deck-tag';
      tag.textContent = t.subject;

      const name = document.createElement('b');
      name.textContent = t.name;

      const sub = document.createElement('small');
      sub.textContent = t.make
        ? '20 questions, different every time · ' + (t.note || '')
        : (t.cards || []).length + ' cards · ' + (t.note || '');

      text.appendChild(tag);
      text.appendChild(name);
      text.appendChild(sub);
      row.appendChild(text);

      row.addEventListener('click', () => {
        // A fresh seed each time, so asking twice gives two different sets.
        const seed = (Date.now() % 2147483647) || 1;
        const made = Lessons.make(t.id, grade, 20, seed);
        if (!made || !made.cards.length) return;
        const deck = Practice.deckFromLesson(made);
        decks.push(deck);
        saveDecks();
        field.value = '';
        deckAdded(deck);
      });

      list.appendChild(row);
    });
  }

  // ---- making one

  function renderPreview() {
    const box = el('deck-preview');
    const notes = el('deck-notes').value;
    box.innerHTML = '';
    if (!notes.trim()) { el('deck-save').disabled = true; return; }

    const r = Practice.parse(notes);
    el('deck-save').disabled = r.cards.length === 0;

    const found = document.createElement('div');
    found.className = 'pr-preview';
    const h = document.createElement('h3');
    h.textContent = 'Found ' + r.cards.length + ' question' + (r.cards.length === 1 ? '' : 's');
    found.appendChild(h);

    r.cards.slice(0, 6).forEach((c) => {
      const p = document.createElement('div');
      p.className = 'pr-pair';
      const b = document.createElement('b');
      b.textContent = c.front;
      const s = document.createElement('span');
      s.textContent = c.back;
      p.appendChild(b); p.appendChild(s);
      found.appendChild(p);
    });
    if (r.cards.length > 6) {
      const more = document.createElement('p');
      more.className = 'pr-skip';
      more.textContent = 'and ' + (r.cards.length - 6) + ' more';
      found.appendChild(more);
    }
    box.appendChild(found);

    // Said out loud rather than silently dropped.
    if (r.skipped.length) {
      const sk = document.createElement('div');
      sk.className = 'pr-preview';
      const h2 = document.createElement('h3');
      h2.textContent = "Couldn't read " + r.skipped.length;
      sk.appendChild(h2);
      r.skipped.slice(0, 4).forEach((line) => {
        const p = document.createElement('p');
        p.className = 'pr-skip';
        p.textContent = line;
        sk.appendChild(p);
      });
      const why = document.createElement('p');
      why.className = 'pr-skip';
      why.textContent = 'These had no term and meaning in them - headings and '
                      + 'notes-to-self usually. Add a dash or a colon if one should be a question.';
      sk.appendChild(why);
      box.appendChild(sk);
    }
  }

  // ---- studying

  function startStudy(deck) {
    studyDeck = deck;
    studyQueue = Practice.dueCards(deck);
    studyDone = 0;
    el('study-title').textContent = deck.name;
    showPracticePane('study');
    renderStudy();
  }

  function renderStudy() {
    const card = studyQueue[0];
    const back = el('study-back');
    if (!card) {
      el('study-front').textContent = studyDone
        ? 'Done for now'
        : 'Nothing due in this deck';
      back.hidden = false;
      el('study-back-text').textContent = studyDone
        ? studyDone + ' answered. The ones you got wrong come back today; the rest come back later.'
        : 'Everything here has been answered recently. Come back tomorrow.';
      el('study-reveal-row').hidden = true;
      el('study-answer-row').hidden = true;
      el('study-left').textContent = '';
      return;
    }
    el('study-front').textContent = card.front;
    el('study-back-text').textContent = card.back;
    back.hidden = true;
    el('study-reveal-row').hidden = false;
    el('study-answer-row').hidden = true;
    el('study-left').textContent = studyQueue.length + ' left';
  }

  function answerStudy(correct) {
    const card = studyQueue[0];
    if (!card || !studyDeck) return;
    if (correct) Practice.markCorrect(card); else Practice.markWrong(card);
    saveDecks();

    studyQueue.shift();
    // A card got wrong is not finished with: back to the end of today's
    // queue, so the session ends when you actually know them.
    if (!correct) studyQueue.push(card);
    studyDone += 1;
    renderStudy();
  }

  const wayPr = el('way-practice');
  if (wayPr) wayPr.addEventListener('click', showPractice);
  const deckNew = el('deck-new');
  if (deckNew) deckNew.addEventListener('click', () => {
    el('deck-name').value = '';
    el('deck-notes').value = '';
    el('deck-preview').innerHTML = '';
    el('deck-save').disabled = true;
    showPracticePane('new');
  });
  const deckNotes = el('deck-notes');
  if (deckNotes) deckNotes.addEventListener('input', renderPreview);
  const deckCancel = el('deck-cancel');
  if (deckCancel) deckCancel.addEventListener('click', () => showPracticePane('decks'));
  const deckSave = el('deck-save');
  if (deckSave) deckSave.addEventListener('click', () => {
    const r = Practice.parse(el('deck-notes').value);
    if (!r.cards.length) return;
    const name = el('deck-name').value.trim() || 'Untitled';
    const deck = Practice.newDeck(name, r.cards);
    decks.push(deck);
    saveDecks();
    deckAdded(deck);
  });
  const sReveal = el('study-reveal');
  if (sReveal) sReveal.addEventListener('click', () => {
    el('study-back').hidden = false;
    el('study-reveal-row').hidden = true;
    el('study-answer-row').hidden = false;
  });
  const sRight = el('study-right');
  if (sRight) sRight.addEventListener('click', () => answerStudy(true));
  const sWrong = el('study-wrong');
  if (sWrong) sWrong.addEventListener('click', () => answerStudy(false));
  const sBack = el('study-back-btn');
  if (sBack) sBack.addEventListener('click', () => { renderDecks(); showPracticePane('decks'); });

  refreshPracticeCard();

  const wayCal = el('way-calendar');
  if (wayCal) wayCal.addEventListener('click', showCalendar);
  const calPrev = el('cal-prev');
  if (calPrev) calPrev.addEventListener('click', () => shiftMonth(-1));
  const calNext = el('cal-next');
  if (calNext) calNext.addEventListener('click', () => shiftMonth(1));
  const calIcs = el('cal-ics');
  if (calIcs) calIcs.addEventListener('click', exportCalendarFile);

  // Each school's checkbox wires itself up in renderSettings.

  // Re-check whenever the app comes back to the foreground — on a phone that
  // is the cheapest moment, and the afternoon-before posting pattern means it
  // is usually early enough to matter.
  document.addEventListener('visibilitychange', () => {
    if (document.hidden || bootFailed) return;
    // Put away last night and taken out this morning: "Today" is another day,
    // whatever the feed has to say and however long it takes to say it.
    renderAlerts();
    renderGlance();
    checkAlerts();
    // An app that is never closed would keep another district's calendar as
    // it was the day it was opened.
    if (PACK.builtInApp) refreshDistrict((PACK.district || {}).orgId);
  });

  // ---------------------------------------------------------------- district

  /**
   * Choosing a district.
   *
   * The app knows of several thousand, from a list built once by searching
   * the platform they all share. It carries only one of them in full; the
   * rest are read from their own public feeds when a parent picks them, and
   * kept on the phone afterwards so the app still answers with no signal.
   */
  const DISTRICTS = (window.DISTRICTS || []).slice();
  const DD = window.DistrictData;

  const bundledOrgId = (BUNDLED.district && BUNDLED.district.orgId) || 0;

  // The district carried in full is always offered, whether or not the
  // search happened to list it, and under its own proper name. The search
  // list names districts after the folder they upload into, which for this
  // one reads "Edison Public Schools" where the district calls itself
  // "Edison Township Public Schools" - and a parent who picks one name
  // should not then see a different one at the top of the screen.
  if (bundledOrgId) {
    const bd = BUNDLED.district || {};
    const row = {
      o: bundledOrgId,
      n: bd.name || 'Your district',
      s: bd.state || (DISTRICTS.find((d) => d.o === bundledOrgId) || {}).s || ((/\.k12\.([a-z]{2})\.us/.exec(bd.url || '') || [])[1] || '').toUpperCase(),
      u: String(bd.url || '').replace(/^https?:\/\//, ''),
      k: (BUNDLED.schools || []).length
    };
    const at = DISTRICTS.findIndex((d) => d.o === bundledOrgId);
    if (at >= 0) DISTRICTS.splice(at, 1);
    DISTRICTS.unshift(row);
  }
  // Offered under the names of its schools too: a parent looks for "Edison
  // Academy", and has no reason to know which district runs it.
  for (const p of HAND) {
    DISTRICTS.push({ o: p.district.orgId, n: p.district.name, s: p.district.state || '',
      u: String(p.district.url || '').replace(/^https?:\/\//, ''), k: p.schools.length,
      also: p.schools.map((s) => ({ n: s.name, as: [s.name, s.shortName].concat(s.aliases || []) }))
        .concat({ n: '', as: (p.names || []).concat(p.nearNames || []) }) });
  }
  const PACK_KEY = (orgId) => 'districtPack:' + orgId;
  // Calendars change a few times a year, so a month-old copy is fine. An
  // older one is read again when there is a connection, and kept, with its
  // age on the screen, when there is not: an old calendar is right about
  // nearly every day, and no calendar is right about none.
  const PACK_MAX_AGE_DAYS = 30;
  // Another district's calendar is read again after a week: days off change.
  const DISTRICT_MAX_AGE_DAYS = 7;

  /** Days since a district read by the app was read. 0 for the built-in one. */
  function packAge(p) {
    if (!p || !p.builtInApp) return 0;
    const age = (Date.now() - Date.parse(p.generatedAt || 0)) / 86400000;
    return age >= 0 ? age : 0;                   // a phone with its clock wrong
  }

  function savedDistrictOrgId() {
    const v = parseInt(store.get('districtOrgId', ''), 10);
    return v > 0 ? v : bundledOrgId;
  }

  function districtRow(orgId) {
    return DISTRICTS.find((d) => d.o === orgId) || null;
  }

  function cachedPack(orgId) {
    const hand = HAND.find((p) => p.district.orgId === orgId);
    if (hand) return hand;                         // came with the app
    try {
      const raw = localStorage.getItem(PACK_KEY(orgId));
      if (!raw) return null;
      const p = JSON.parse(raw);
      if (!p || !p.calendar || !p.district || (p.district.orgId && p.district.orgId !== orgId)) return null;
      // Saved with what each date meant to the version that saved it. Read the
      // titles again, or a rule fixed today would still be wrong for a month.
      if (DD) for (const e of p.calendar || []) if (!e.fixed) e.kind = DD.eventKind(RULES, e.rawTitle || e.title);
      return p;
    } catch (e) { return null; }
  }

  function cachePack(orgId, pack) {
    // Only ever one district's copy on the phone. A family uses one
    // district, and a big one runs to most of a megabyte; keeping every
    // district anyone ever looked at would eventually fill the quota and
    // start failing the save that matters.
    //
    // The old one goes only once the new one is safely down. A phone out of
    // room used to end up with neither.
    const keep = PACK_KEY(orgId), text = JSON.stringify(pack);
    const save = () => { try { localStorage.setItem(keep, text); return true; } catch (e) { return false; } };
    const old = [];
    let saved = save();
    try {
      for (let i = 0; i < localStorage.length; i++) {
        const k = localStorage.key(i);
        if (k && k.indexOf('districtPack:') === 0 && k !== keep) old.push([k, localStorage.getItem(k)]);
      }
      for (const [k] of old) localStorage.removeItem(k);
    } catch (e) { /* ignore */ }
    // Perhaps it only fits where the old one was. If not, the old one is put
    // back: there is room for it, since it was there a moment ago.
    if (!saved) {
      saved = save();
      if (!saved) for (const [k, v] of old) { try { localStorage.setItem(k, v); } catch (e) { /* ignore */ } }
    }
    // A full or blocked store just means we read it again next time, but a
    // parent who will be somewhere with no signal should know that.
    packNotSaved = !saved;
  }
  // `var`: Settings can be drawn before this line is reached.
  var packNotSaved = false;

  function readDistrict(orgId, onStep) {
    const row = districtRow(orgId);
    return DD.build({
      orgId: orgId,
      name: row ? row.n : 'Your district',
      url: row && row.u ? 'https://' + row.u : ''
    }, RULES, onStep);
  }

  let districtTried = {};

  /** Replaces a saved copy that has got old, without making anybody wait. */
  async function refreshDistrict(orgId) {
    const worn = PACK.builtInApp && (packAge(PACK) > DISTRICT_MAX_AGE_DAYS || PACK.reader !== DD.READER ||
                                     (PACK.unread || []).length > 0 || PACK.retry);
    if (!DD || !worn) return;
    // Not at every look at the app: one that will not answer is asked again
    // an hour later.
    if (districtTried.orgId === orgId && Date.now() - districtTried.at < 3600e3) return;
    districtTried = { orgId: orgId, at: Date.now() };
    let p = null;
    try { p = await readDistrict(orgId); } catch (e) { return; }   // the old one stays, and says its age
    // They moved on meanwhile. Checked before saving, not after: only one
    // district is kept, so saving this one would throw away the new one's.
    if (savedDistrictOrgId() !== orgId || (PACK.district || {}).orgId !== orgId) return;
    if (!p.calendar.length && PACK.calendar.length) return;        // half a reply is not a newer copy
    p = DD.renew(PACK, p, E.isoOf(E.todayIn(PACK.district.timeZone)), RULES);
    cachePack(orgId, p);
    PACK = p;
    applySchool();
    renderSettings();
    const picking = el('welcome-schools');
    if (picking && !picking.hidden && !el('welcome').hidden) showWelcomeStep('schools');
  }

  /**
   * Makes `orgId` the district in use, fetching its information if this is
   * the first time. Returns true if it worked.
   */
  // Reading a district takes a few seconds, and they may pick another one, or
  // keep the one they had, before it is done. Only the last thing they chose
  // is acted on.
  let districtAsked = 0;

  async function useDistrict(orgId, onStep) {
    const mine = ++districtAsked;
    if (!orgId || orgId === bundledOrgId) {
      PACK = BUNDLED;
      store.set('districtOrgId', String(bundledOrgId));
      return true;
    }
    let p = cachedPack(orgId);
    if (!p) {
      if (!DD) return false;
      p = await readDistrict(orgId, onStep);
      if (mine !== districtAsked) return null;
      cachePack(orgId, p);
    }
    PACK = p;
    store.set('districtOrgId', String(orgId));
    return true;
  }

  // Punctuation is never what anybody is looking for: "St Mary's", "st. marys".
  const plain = (s) => String(s || '').toLowerCase().replace(/['’.]/g, '').replace(/[^a-z0-9]+/g, ' ').trim();

  /**
   * Districts whose name starts with, or contains, what has been typed. When
   * nothing does, the ones a letter or two away: "Edisson", "Conro".
   */
  function searchDistricts(q, limit) {
    const s = plain(q);
    if (s.length < 2) return [];
    const starts = [], contains = [];
    for (const d of DISTRICTS) {
      const n = plain(d.n);
      if (n.startsWith(s) || (d.also && s.length > 2 && ownSchool(d, s))) starts.push(d);
      else if (n.indexOf(s) >= 0 || (d.s || '').toLowerCase() === s) contains.push(d);
      if (starts.length >= limit && !HAND.length) break;
    }
    // One whose school was asked for by name goes first, and one that only
    // shares a word with what was typed goes after the districts of that name.
    const exact = (d) => (d.also && ownSchool(d, s, true) ? 1 : 0), only = (d) => (d.also && !plain(d.n).startsWith(s) ? 1 : 0);
    starts.sort((a, b) => exact(b) - exact(a) || only(a) - only(b));
    if (starts.length >= limit) { const h = starts.find((d) => d.also); starts.length = limit; if (h && starts.indexOf(h) < 0) starts[limit - 1] = h; }
    const found = starts.concat(contains);
    if (found.length || s.length < 4) return found.slice(0, limit);

    // Every word is there, in another order or with the state: "Franklin
    // Township NJ".
    const typed = s.split(' ');
    const has = DISTRICTS.filter((d) => { const n = ' ' + plain(d.n + ' ' + (d.s || '')); return typed.every((t) => n.indexOf(' ' + t) >= 0); });
    if (has.length) return has.slice(0, limit);

    const near = [];
    for (const d of DISTRICTS) {
      const words = plain(d.n).split(' ');
      let total = 0;
      for (const t of typed) {
        const max = t.length >= 8 ? 2 : t.length >= 4 ? 1 : 0;
        const best = Math.min.apply(null, words.map((w) => w.charAt(0) === t.charAt(0) ? E.editDistance(t, w, max) : 9));
        total += best <= max ? best : 100;
      }
      if (total < 100) near.push({ d: d, total: total });
    }
    return near.sort((a, b) => a.total - b.total).slice(0, limit).map((x) => x.d);
  }

  /** The school of a district typed in by hand that a search is after. */
  function ownSchool(d, typed, exact) {
    const hit = (d.also || []).find((s) => s.as.some((n) => {
      const a = plain(n);
      return exact ? / /.test(a) && (typed === a || typed.indexOf(a) === 0) : a.indexOf(typed) === 0 || (a.length > 4 && / /.test(a) && typed.indexOf(a) === 0);
    }));
    return hit || null;
  }

  /**
   * "Request my school": an email from them to us, written as far as it can
   * be. Nothing leaves the phone until they press Send in their own email app,
   * so the promise that the app sends nothing still holds.
   */
  function requestSchool(p, name, why) {
    const to = (document.querySelector('a[href^="mailto:"]') || {}).href || '';
    p.textContent = '';
    p.hidden = !to;
    if (!to) return;
    const a = document.createElement('a');
    a.href = to.split('?')[0] + '?subject=' + encodeURIComponent('Add my school to Schoolo') +
      '&body=' + encodeURIComponent('School or district: ' + name + '\nTown and state: \nIts website, if you know it: \n');
    a.textContent = 'Request my school';
    p.appendChild(document.createTextNode(why + ' '));
    p.appendChild(a);
    p.appendChild(document.createTextNode('. It opens an email to us with the name filled in, and nothing goes until you send it.'));
  }

  function renderDistrictResults() {
    const box = el('district-results');
    const note = el('district-note');
    if (!box) return;
    const q = (el('district-search') || {}).value || '';
    box.textContent = '';
    const wish = el('ask-school');
    if (wish) wish.hidden = true;
    if (q.trim().length < 2) {
      note.textContent = DISTRICTS.length
        ? DISTRICTS.length.toLocaleString() + ' districts to choose from.'
        : '';
      return;
    }
    const hits = searchDistricts(q, 10);
    if (wish) requestSchool(wish, q.trim(), 'Yours isn’t here?');
    if (!hits.length) {
      note.textContent = 'No district here matches “' + q.trim() + '”. Check the spelling, or try just the town’s ' +
        'name. If it still isn’t listed, this app can’t read that district yet.';
      return;
    }
    note.textContent = '';
    const typed = plain(q);
    if (!hits.some((d) => plain(d.n).indexOf(typed) >= 0 || typed.split(' ').every((t) => (' ' + plain(d.n + ' ' + (d.s || ''))).indexOf(' ' + t) >= 0) || (d.also && ownSchool(d, typed)) || (d.s || '').toLowerCase() === typed)) {
      note.textContent = 'Nothing is spelled exactly that way. These are close.';
    } else if (hits.some((d) => !d.s && sameName(d) > 1)) {
      note.textContent = 'Some districts share a name, and not every one has its state here. ' +
        'The next screen says what we know about it, so you can tell if it’s yours.';
    }
    for (const d of hits) {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 'dresult';
      const name = document.createElement('b');
      name.textContent = d.n;
      const sub = document.createElement('span');
      const has = d.also && ownSchool(d, typed);
      sub.textContent = [d.s || 'State not listed', d.k ? d.k + ' schools' : '', has && has.n ? 'includes ' + has.n : ''].filter(Boolean).join(' · ');
      b.appendChild(name);
      b.appendChild(sub);
      b.addEventListener('click', () => pickDistrict(d));
      box.appendChild(b);
    }
  }

  function sameName(d) {
    const n = plain(d.n);
    return DISTRICTS.filter((x) => plain(x.n) === n).length;
  }

  // The schools ticked in the district they came from, so a wrong tap in the
  // list does not lose them.
  const pickedIn = {};

  let picking = 0;

  async function pickDistrict(d) {
    const mine = ++picking;
    const note = el('district-note');
    const box = el('district-results');
    if (box) box.textContent = '';
    if (note) note.textContent = 'Getting ' + d.n + "'s calendar…";
    try {
      const before = savedDistrictOrgId();
      const ok = await useDistrict(d.o, (s) => { if (note && mine === picking) note.textContent = s + '…'; });
      if (ok === null) return;                        // they chose something else
      if (!ok) throw new Error('could not load');
      // Changing district makes the old choice of schools meaningless. Only
      // now, though: one that could not be read has changed nothing.
      if (d.o !== before) {
        pickedIn[before] = schoolIds;
        schoolIds = pickedIn[d.o] || [];
        saveSchools();
        liveNews = [];              // the last district's, and its teachers
        liveStaff = [];
        store.set('news', '[]');
      }
      bootFailed = false;
    } catch (e) {
      if (note && mine === picking) note.textContent = "Couldn't read that district's calendar. Try again, or pick another.";
      return;
    }
    showWelcomeStep('schools');
    sayWhich(d, mine);
    refreshDistrict(d.o);
  }

  /**
   * "Is this your Lincoln County Schools?" For a district whose state isn't in
   * the list: what its own posts say about where it is, so that somebody from
   * the other Lincoln County sees it here and not on the first snow day. When
   * the posts don't say, neither does this.
   */
  async function sayWhich(d, mine) {
    const box = el('welcome-which');
    if (!box) return;
    box.hidden = !!d.s;
    box.textContent = '';
    if (d.s) return;
    const line = (tag, text) => { const x = document.createElement(tag); x.textContent = text; box.appendChild(x); return x; };
    line('b', 'Is this your ' + d.n + '?');
    const says = line('div', 'Our list doesn’t say which state it’s in. Checking its own posts…');
    const w = await DistrictData.fetchWhereabouts(d.o);
    if (mine !== picking) return;
    says.textContent = 'Our list doesn’t say which state it’s in.' + whereaboutsText(w);
    if (w && w.post) line('div', 'Its latest post' + (w.on ? ', ' + E.friendlyDay(w.on) : '') + ': “' + w.post + '”');
    line('div', 'If that isn’t yours, choose a different district below.');
  }

  function whereaboutsText(w) {
    if (!w) return ' Its posts can’t be read right now, so check that the schools are yours.';
    if (w.state) return ' Its own posts point to ' + w.state + (w.zone ? ', on ' + w.zone + ' time.' : '.');
    if (w.zone) return ' It’s on ' + w.zone + ' time, and its posts don’t say more.';
    return ' Its posts don’t say either.';
  }

  function districtName() {
    return (PACK.district && PACK.district.name) || 'Your district';
  }

  function districtShort() {
    const eng = new E.AnswerEngine(PACK, RULES);
    return eng.districtShort;
  }

  /**
   * The app's name, mark and small print all depend on whose schools it is
   * answering for, so none of them is written into the page.
   *
   * The small print in particular has to be honest about two different
   * things: for the district carried in full it is built from pages that
   * are linked under every answer; for a district read live there are no
   * pages, only the calendar and the closings.
   */
  function renderBranding() {
    // While the district question is on screen, nothing has been chosen, so
    // the app must not claim a district. Someone in Ohio opening this for
    // the first time was shown "Edison School Answers - Edison Township
    // Public Schools" directly above the words "Which district?", which
    // reads as though the question had already been answered, wrongly.
    //
    // This lives here rather than at the point the screen is drawn, because
    // the background check for closings re-renders when it finishes and was
    // quietly putting the wrong name back a second later.
    const choosing = (function () {
      const w = el('welcome'), d = el('welcome-district');
      return !!(w && d && !w.hidden && !d.hidden);
    })();
    if (choosing) {
      const t = el('apptitle');   if (t) t.textContent = 'Schoolo';
      const m = el('home-mark');  if (m) m.textContent = 'S';
      const s = el('scopeline');  if (s) s.textContent = 'Choose your district';
      const dis = el('disclaimer'); if (dis) dis.textContent = '';
      try { document.title = 'Schoolo'; } catch (e) { /* ignore */ }
      return;
    }

    const short = districtShort();
    const mark = el('home-mark');
    if (mark) mark.textContent = 'S';

    // The name stays put. It used to read "<District> School Answers", which
    // made the app's name change depending on where you lived and left three
    // different names between here, the iPhone app and the stores. The
    // district has not been lost - it moved to the line underneath, which is
    // where the schools already were.
    const title = el('apptitle');
    if (title) title.textContent = 'Schoolo';

    const head = el('askhead');
    if (head) {
      head.textContent = (short && short !== 'the district')
        ? 'Ask about ' + short + ' schools.' : 'Ask about your schools.';
    }

    try {
      document.title = (short && short !== 'the district') ? 'Schoolo · ' + short : 'Schoolo';
    } catch (e) { /* ignore */ }

    const dis = el('disclaimer');
    if (!dis) return;
    dis.textContent = '';
    const site = siteHost();
    const parts = [
      hasPages()
        ? "Unofficial. Built from the district's own public pages, which are linked under every answer."
        : "Unofficial. Built from the calendar and announcements " + districtName() + ' publishes itself.',
      blind() ? ' Emergency closings don’t show here. For those, the district’s own calls and '
        : ' For same-day closings, the district’s own notifications and '
    ];
    dis.appendChild(document.createTextNode(parts[0] + parts[1]));
    if (site) {
      const a = document.createElement('a');
      a.href = 'https://' + site;
      a.target = '_blank';
      a.rel = 'noopener';
      a.textContent = site;
      dis.appendChild(a);
      dis.appendChild(document.createTextNode(' are the official word.'));
    } else {
      dis.appendChild(document.createTextNode('its website are the official word.'));
    }
  }

  /** The district's website without the scheme, for saying out loud. */
  function siteHost() {
    const u = (PACK.district && PACK.district.url) || '';
    return u.replace(/^https?:\/\//, '').replace(/\/+$/, '');
  }

  /**
   * Whether this district's pages have been read. Only the bundled district
   * has them; for the others the app has the calendar and the closings but
   * no policies, bell times or office numbers, and should say so plainly
   * rather than letting a parent wonder why it keeps drawing a blank.
   */
  function hasPages() {
    return !!(PACK.facts && PACK.facts.length);
  }

  // ---------------------------------------------------------------- welcome

  /**
   * Shown once, to someone who has not said whose schools they care about.
   * "Skip for now" is there deliberately: nobody should be made to fill in a
   * form before they can look at anything.
   */
  function showWelcomeStep(which) {
    const d = el('welcome-district'), s = el('welcome-schools');
    if (!d || !s) return;
    d.hidden = which !== 'district';
    s.hidden = which !== 'schools';
    if (which === 'schools') {
      buildPicker(el('welcome-picker'), 'wel-', null);
      syncPickers();
      // Said before they settle on it, not after their first question.
      const about = el('welcome-note');
      if (about) {
        about.hidden = engine().publishesSchoolSchedule;
        about.textContent = about.hidden ? '' : districtName() + ' doesn’t publish its days off and half days where ' +
          'this app can read them. Closings that it announces will still show, but questions about the calendar won’t get an answer.';
      }
    } else {
      renderBranding();
      const keep = el('welcome-keep');
      if (keep) {
        keep.hidden = !mayKeep();
        keep.textContent = 'Keep ' + districtName();
      }
      renderDistrictResults();
      const box = el('district-search');
      if (box) setTimeout(() => { try { box.focus(); } catch (e) { /* ignore */ } }, 50);
    }
  }

  function showWelcome(step) {
    const w = el('welcome');
    if (!w) return;
    w.hidden = false;
    el('thread').hidden = true;
    el('composer').hidden = true;
    showWelcomeStep(step || (DISTRICTS.length > 1 ? 'district' : 'schools'));
  }

  /** Whether there is a district in use to go back to. */
  function mayKeep() {
    return !bootFailed && settled;
  }

  /** Leaves the "different district" screen with the one already in use. */
  function keepDistrict() {
    const w = el('welcome');
    if (w && !w.hidden && mayKeep()) closeWelcome();
  }

  function closeWelcome() {
    districtAsked++;
    const w = el('welcome');
    if (w) w.hidden = true;
    settled = true;
    stepHome();
    goHome();                    // answers about the last district's schools
    el('thread').hidden = false;
    el('composer').hidden = false;
    store.set('welcomed', '1');
    loadClosings();
    renderChips();
    applySchool();
    renderSettings();
    checkAlerts();
    loadStaff();
  }

  el('welcome-done').addEventListener('click', closeWelcome);
  el('welcome-skip').addEventListener('click', closeWelcome);

  const keepBtn = el('welcome-keep');
  if (keepBtn) keepBtn.addEventListener('click', closeWelcome);

  const backBtn = el('welcome-back');
  if (backBtn) backBtn.addEventListener('click', () => showWelcomeStep('district'));

  const dsearch = el('district-search');
  if (dsearch) {
    let t = null;
    dsearch.addEventListener('input', () => {
      clearTimeout(t);
      t = setTimeout(renderDistrictResults, 90);
    });
  }

  const changeBtn = el('change-district');
  if (changeBtn) {
    changeBtn.addEventListener('click', () => {
      const sheet = el('sheet');
      if (sheet && sheet.open) sheet.close();
      hideCalendar();
      hidePractice();
      stepInto('welcome');
      showWelcome('district');
    });
  }

  // Restoring a district chosen on an earlier visit. Everything below runs
  // whether or not that works, so a district whose feed is briefly down
  // leaves the app usable rather than blank.
  (async function boot() {
    // A reload always opens on the summary, whichever screen it was on.
    try { if (history.state) history.replaceState(null, ''); } catch (e) { /* ignore */ }

    const saved = savedDistrictOrgId();
    if (saved !== bundledOrgId) {
      // The built-in district is somebody else's. Answering from it, under
      // its name, to a family that chose another would be worse than asking.
      const asked = districtAsked + 1;
      const row = districtRow(saved), waiting = !cachedPack(saved);
      let got = false;
      if (waiting) {
        // Not a question box over a district that is somebody else's.
        bootFailed = true;
        showWelcome('district');
        const box = el('district-search'), note = el('district-note');
        if (box && row) box.value = row.n;
        if (note) note.textContent = 'Reading the calendar of ' + (row ? row.n : 'your district') + '…';
      }
      try { got = await useDistrict(saved); } catch (e) { /* asked again below */ }
      // They picked another one while this was being read, and are in it.
      if (got === null || asked !== districtAsked) return;
      bootFailed = !got;
      if (!bootFailed && waiting) {
        el('welcome').hidden = true;
        el('thread').hidden = false;
        el('composer').hidden = false;
      }
      if (bootFailed) {
        const box = el('district-search');
        if (box && row) box.value = row.n;
        showWelcome('district');
        const note = el('district-note');
        if (note) {
          note.textContent = 'I couldn’t get ' + (row ? row.n + '’s' : 'your district’s') +
            ' calendar, and there is no copy on this phone. Check your connection, then choose it again.';
        }
        return;
      }
      refreshDistrict(saved);
    }

    loadClosings();
    renderChips();
    renderBranding();
    applySchool();
    renderSettings();
    checkAlerts();
    loadStaff();

    if (!settled) {
      showWelcome();
      return;
    }

    // Holding the app's icon on a phone offers "Is there school tomorrow?"
    // and "Next day off" - the two things worth a shortcut, because they are
    // what you want at the moment you are deciding whether to set an alarm.
    // Each opens the app with the question already asked.
    try {
      const q = new URLSearchParams(location.search).get('ask');
      if (q && q.trim()) {
        history.replaceState(null, '', location.pathname);   // don't re-ask on reload
        ask(q.trim());
      }
    } catch (e) { /* a shortcut that does not fire is not worth an error */ }
  })();

  if ('serviceWorker' in navigator && location.protocol.startsWith('http')) {
    navigator.serviceWorker.register('sw.js').catch(() => { /* offline is a bonus, not a requirement */ });

    // An update takes effect on the NEXT open, because this page already
    // loaded the old files before the new ones finished saving. For an app
    // whose job is to be right at 6:45am that is one open too many: a fix
    // published tonight should not still be wrong tomorrow morning.
    //
    // So when the new version takes over, reload - but only while nothing
    // has been asked yet. Yanking the page out from under someone reading
    // an answer would be worse than showing them yesterday's build.
    // Only on an update, never on a first visit: on a first visit there is
    // no controller yet, the page already has the newest files, and
    // reloading would just be a flicker for nothing.
    //
    // Holding the reload back used to mean saying nothing at all: the new
    // version sat downloaded and ready while the page carried on answering
    // from the old one, for as long as the app stayed open, with no way for
    // anyone to know. Now that case gets a line offering the choice, which
    // is the only honest thing to do with an update somebody cannot see.
    const hadController = !!navigator.serviceWorker.controller;
    let reloading = false;
    navigator.serviceWorker.addEventListener('controllerchange', () => {
      if (reloading || !hadController) return;
      if (asked) { showUpdateBar(); return; }
      reloading = true;
      location.reload();
    });
  }
})();
