/*
 * district.js — builds a district's information in the app itself.
 *
 * The app ships with one district collected in full: its pages, its bell
 * times, its office numbers. That collection takes an hour of crawling and
 * produces most of a megabyte, so it cannot be done for every district, and
 * certainly not in a phone.
 *
 * But the part parents ask about most — is there school, is it a half day,
 * when is the break, is it closed for snow — comes from feeds that every
 * district on this platform publishes openly, keyed only by a number. Those
 * can be read on the spot, in a few seconds, from the phone itself.
 *
 * So a district the app has never seen still answers the questions that get
 * asked at 6:45am. It just cannot answer "what is the dress code", because
 * nobody has read that district's pages. The app says so rather than
 * guessing.
 *
 * Everything here mirrors ingest/lib/Calendar.ps1, deliberately and line for
 * line where it can: the same calendar read two ways has to mean the same
 * thing, or the stored district and a live one would disagree.
 */
(function (global) {
  'use strict';

  const API = 'https://thrillshare-cmsv2.services.thrillshare.com/api/v4/o';

  // ================================================================ iCal

  /** RFC 5545 line unfolding: a line break followed by a space continues. */
  function unfold(text) {
    return String(text || '').replace(/\r?\n[ \t]/g, '');
  }

  function unescapeText(s) {
    if (!s) return '';
    return String(s)
      .replace(/\\[nN]/g, '\n')
      .replace(/\\,/g, ',')
      .replace(/\\;/g, ';')
      .replace(/\\\\/g, '\\')
      .trim();
  }

  function propRaw(body, name) {
    const m = new RegExp('^' + name + '([^:\\r\\n]*):(.*)$', 'm').exec(body);
    if (!m) return null;
    return { params: m[1], value: m[2].trim() };
  }

  function prop(body, name) {
    const r = propRaw(body, name);
    return r ? r.value : '';
  }

  /**
   * "20261126" or "20261126T143000Z" -> {y, m, d, midnight}. Null if
   * unparseable. A time in UTC is the day it is in the district: 8 in the
   * evening on the 25th in New Jersey is written as the 26th.
   */
  function parseIcsDate(v, timeZone) {
    const m = /^(\d{4})(\d{2})(\d{2})(?:T(\d{2})(\d{2})(\d{2})(Z?))?/.exec(String(v || '').trim());
    if (!m) return null;
    const y = +m[1], mo = +m[2], d = +m[3];
    if (mo < 1 || mo > 12 || d < 1 || d > 31) return null;
    if (m[7]) {
      try {
        const at = {};
        new Intl.DateTimeFormat('en-US', { timeZone: timeZone || 'America/New_York', hourCycle: 'h23', year: 'numeric', month: 'numeric',
          day: 'numeric', hour: 'numeric', minute: 'numeric' }).formatToParts(new Date(Date.UTC(y, mo - 1, d, +m[4], +m[5])))
          .forEach((x) => { at[x.type] = +x.value; });
        return { y: at.year, m: at.month, d: at.day, midnight: !at.hour && !at.minute };
      } catch (e) { /* a zone this browser does not know */ }
    }
    return { y: y, m: mo, d: d, midnight: m[4] === '00' && m[5] === '00' };
  }

  function iso(p) {
    return p.y + '-' + String(p.m).padStart(2, '0') + '-' + String(p.d).padStart(2, '0');
  }

  function addDaysIso(p, n) {
    const t = new Date(Date.UTC(p.y, p.m - 1, p.d + n));
    return { y: t.getUTCFullYear(), m: t.getUTCMonth() + 1, d: t.getUTCDate() };
  }

  /**
   * Parses VEVENT blocks into plain records.
   *
   * The one thing worth stating twice: for an all-day event the iCalendar
   * end date is EXCLUSIVE. A day off covering only the 26th is written
   * DTSTART 26th, DTEND 27th. Stored as-is, every break in the app would run
   * a day long. The end is converted to the last day actually covered, so a
   * one-day event has the same start and end. An end at midnight is the end of
   * the day before, too.
   */
  function parseIcs(text, timeZone) {
    const body = unfold(text);
    const out = [];
    const re = /BEGIN:VEVENT([\s\S]*?)END:VEVENT/g;
    let m;
    while ((m = re.exec(body)) !== null) {
      const b = m[1];
      const startRaw = propRaw(b, 'DTSTART');
      if (!startRaw) continue;

      const allDay = /VALUE=DATE(?!-TIME)/.test(startRaw.params) || /^\d{8}$/.test(startRaw.value);
      const start = parseIcsDate(startRaw.value, timeZone);
      if (!start) continue;

      let end = start;
      const endRaw = propRaw(b, 'DTEND');
      if (endRaw && endRaw.value) {
        let e = parseIcsDate(endRaw.value, timeZone);
        if (e) {
          if (allDay || (e.midnight && iso(e) > iso(start))) {
            e = addDaysIso(e, -1);
            if (iso(e) < iso(start)) e = start;
          }
          end = e;
        }
      }

      out.push({
        uid: prop(b, 'UID'),
        summary: unescapeText(prop(b, 'SUMMARY')),
        description: unescapeText(prop(b, 'DESCRIPTION')),
        date: iso(start),
        endDate: iso(end),
        allDay: !!allDay
      });
    }
    return out;
  }

  /** The timezone the district publishes its calendar in. */
  function icsTimeZone(text) {
    const m = /TZID:([^\r\n;]+)/.exec(String(text || ''));
    return m ? m[1].trim() : '';
  }

  // ================================================== what an entry means

  const DEFAULT_KINDS = [
    { kind: 'event', pattern: '^(?!.*\\bcancel).*(?:\\b(?:hearings?|town\\s+halls?|forums?|workshops?|surveys?|meetings?|committees?|task\\s+force|discussion|proposed|proposal|vote\\s+on)\\b.*\\bschools?\\s+(?:closings?|closures?|consolidations?)\\b|\\bschools?\\s+(?:closings?|closures?|consolidations?)\\W+(?:\\w+\\s+)?(?:hearings?|town\\s+halls?|forums?|surveys?|workshops?|information(?:al)?|meetings?|committees?|task\\s+force|discussion|vote|proposals?)\\b)' },
    { kind: 'check', pattern: '\\b(?:early[\\s-]+(?:dismissal|release|out)|half[\\s-]*day|delayed[\\s-]+opening|late[\\s-]+start|single\\s+session|no[\\s-]+school|student\\s+holiday|day\\s+off)\\b\\W*(?:(?:is|has\\s+been)\\s+)?(?:cancel+ed|postponed)\\b|^\\W*cancel+ed\\W+(?:early[\\s-]+(?:dismissal|release|out)|half|delayed|late[\\s-]+start|single|no[\\s-]+school|student\\s+holiday)\\b' },
    { kind: 'event', pattern: '\\b(?:dismissal|release|opening|start|arrival)\\s+drills?\\b|\\b(?:athletes?|teams?)\\b.{0,20}\\bearly\\s+(?:release|dismissal)|\\bearly\\s+(?:release|dismissal)\\s+for\\s+(?:[\\w-]+\\s+){0,3}(?:athletes?|teams?|meets?|games?|tournaments?|trips?)\\b|\\bclosed[\\s-]+toed?\\b|\\bclosed\\s+(?:session|campus|meeting|practice|rehearsal|captioning)\\b|\\bhalf[\\s-]*day\\s+(?:pre-?k|preschool|kinder\\w*|programs?|camps?|field|trips?|sessions?\\s+(?:for|of|with)|workshops?)\\b|\\bno\\s+early[\\s-]+(?:dismissal|release|out)\\b|\\bno\\s+(?:late|delayed)\\s+(?:start|opening|arrival)s?\\b|\\bno\\s+half[\\s-]*days?\\b|\\bno\\s+single\\s+session\\b|\\bno[\\s-]+school\\s+(?:newsletters?|suppl(?:y|ies)|nurse|board|store|lunch|pictures?|bus(?:es)?|uniforms?)\\b|\\bschools?\\s+closed\\s+to\\s+(?:visitors|the\\s+public)\\b' },
    { kind: 'event', pattern: '\\b(?:early[\\s-]+(?:dismissal|release)|late[\\s-]+(?:start|arrival)|delayed[\\s-]+opening|(?:hour|hr)\\s+delay|(?:school\\s+)?closings?)\\s+(?:(?:permission|announcement|information|safety)\\s+)?(?:schedules?\\s+(?:posted|available|reminder|review)|nights?|surveys?|forms?|slips?|procedures?|polic\\w+|requests?|protocols?|drills?|test|notes?|passes)\\b(?!.*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b)|\\b(?:skating|pizza|dance|swim)\\s+party\\b' },
    { kind: 'event', pattern: '^(?!.*\\b(?:no[\\s-]+school|schools?\\s+closed|student\\s+holiday|early|late|delay\\w*|half)\\b).*(?:\\bclosed\\s+to\\s+(?:the\\s+)?(?:public|visitors)\\b|\\b(?:executive|board|work)\\s+sessions?\\b.*\\bclosed\\b|\\b(?:pantry|weight\\s+room|swim|pool|library|gym|store|track|cafeteria)\\b.*\\bclosed\\b|\\b(?:staff|teacher|professional)\\b.*\\b(?:council|committee|advisory)\\b(?!.*\\bno\\s+students?\\b))' },
    { kind: 'closed', pattern: '\\b(?:no[\\s-]+(?:school|classes)|schools?\\s+closed|students?\\s+holiday|(?:winter|spring|fall|thanksgiving)\\s+break)\\b.*(?:\\b|\\W)(?:(?:half|1/2|½)[\\s-]*days?|early[\\s-]+(?:dismissal|release|out))\\b.{0,25}\\b(?:teachers?|staff|employees?|faculty|personnel|custod\\w+|office)\\b|\\b(?:no[\\s-]+(?:school|classes)|schools?\\s+closed|students?\\s+holiday|(?:winter|spring|fall|thanksgiving)\\s+break)\\b.*\\b(?:teachers?|staff|employees?|faculty|personnel|offices?)\\b.{0,15}(?:\\b|\\W)(?:(?:half|1/2|½)[\\s-]*days?|early[\\s-]+(?:dismissal|release|out))\\b' },
    { kind: 'check', pattern: '\\bno[\\s-]+school\\s+for\\s+(?:\\w+\\s+){0,3}(?:without|not\\s+test\\w*|who)\\b|\\bno[\\s-]+school\\s+(?:for\\s+)?(?:9|1[0-2]|[1-8])(?:\\s*(?:,|&|and)\\s*(?:and\\s+)?\\d{1,2})+' },
    { kind: 'check', pattern: '^(?!.*\\bno[\\s-]+early\\b).*(?:\\b(?:no[\\s-]+school|schools?\\s+closed)\\b.*\\b(?:half[\\s-]*days?|early[\\s-]+(?:dismissal|release))\\b|\\b(?:half[\\s-]*days?|early[\\s-]+(?:dismissal|release))\\b.*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b)' },
    { kind: 'check', pattern: '^\\W*(?:9|10|11)(?::[0-5]\\d)?\\s*(?:a\\.?m\\.?)?\\s+(?:school\\s+)?(?:start|opening|arrival)\\b|\\b(?:schools?|classes|students?)\\s+(?:(?:day|will|to)\\s+)*(?:opens?|starts?|begins?|arrives?|reports?)\\s+(?:at\\s+|@\\s*)?(?:10|11)(?::[0-5]\\d)?(?![\\d:])|\\b(?:schools?|classes|students?)\\s+(?:(?:day|will)\\s+)*(?:opens?|starts?|begins?)\\s+(?:\\w+\\s+)?(?:hours?|minutes)\\s+late\\b' },
    { kind: 'early_dismissal', pattern: '\\bschools?\\s+(?:(?:day|will)\\s+)*(?:clos(?:e|es|ing)|ends?|dismiss(?:es)?|releases?|lets?\\s+out)\\s+(?:an?\\s+|one\\s+|two\\s+|three\\s+|[1-3]\\s+)(?:hours?|hrs?)\\s+early\\b|\\bschools?\\s+(?:(?:day|will)\\s+)*ends?\\s+(?:at\\s+|@\\s*)(?:noon|1[0-2]|1)(?::[0-5]\\d)?(?![\\d:])' },
    { kind: 'closed', pattern: '\\bno\\s+(?:hay|habr[aá])\\s+(?:clases?|escuela)\\b|\\bschools?\\s+off\\b(?!\\s*(?:campus|site))|^\\W*ski\\s+week\\W*$' },
    { kind: 'check', pattern: '\\bnon-?\\s*student\\s+(?:contact|work|report)\\s+days?\\b|^\\W*(?:(?:parent|teacher|family|student|fall|spring|p/?t)[\\s/&-]+)*conferences?\\s+days?\\W*$|\\bsuspensi[oó]n\\s+de\\s+clases\\b' },
    { kind: 'early_dismissal', pattern: '\\b(?:schools?(?:\'s)?|classes|students)\\s+(?:(?:is|are|day|will)\\s+)*(?:out|ends?|let\\s+out|released?)\\s+(?:at\\s+|@\\s*)(?:noon|1[0-2]|1)(?::[0-5]\\d)?(?![\\d:])|\\b(?:noon|1[0-2]|1)(?::[0-5]\\d)?\\s*(?:p\\.?m\\.?)?\\s+student\\s+release\\b' },
    { kind: 'delayed_opening', pattern: '^\\W*(?:delay\\s+day|(?:one|two|three|[1-3])[\\s-]*(?:hour|hr)\\s+delay)\\b|\\bdelay\\b\\W+(?:one|two|three|[1-3])[\\s-]*(?:hours?|hrs?)\\b' },
    { kind: 'check', pattern: '\\bno[\\s-]+school\\s+(?:[ap]\\.?m\\.?)\\b|\\bno\\s+(?:[ap]\\.?m\\.?)\\s+(?:classes|school)\\b|\\bno\\s+in-?\\s?person\\s+(?:school|classes|learning)\\b|\\bnon-?\\s?(?:contract|pupil)\\s+days?\\b|\\b(?:student|conference)s?\\s+release\\s+days?\\b|\\b(?:trade|curriculum)\\s+days?\\W*$|\\bsynchronous\\s+(?:learning\\s+)?days?\\b|^(?!.*\\b(?:no[\\s-]+school|closed|holiday|early|half|late|delay\\w*|dismiss\\w*)\\b)(?!.*(?:1/2|½)).*(?:\\b(?:teacher|staff|faculty|professional|classroom)s?\'?s?\\s+(?:workshop|learning|growth|collaboration|preparation|articulation|training|data|meeting)\\s+days?|\\b(?:professional|faculty|staff)\\s+days?)\\W*$|\\bopening\\s+day\\s+for\\s+(?:all\\s+)?(?:staff|teachers|faculty)\\b|\\bschool(?:\'s|\\s+is)?\\s+out\\b(?=\\s*(?:$|[-–—!,.(:]|for\\s+(?!the\\s+(?:summer|evening))))(?!\\W*(?:early|at|@)\\b)' },
    { kind: 'closed', pattern: '^\\W*off\\W*$|\\bno\\s+schl?\\b|\\bnoschool\\b' },
    { kind: 'check', pattern: '^\\W*presidents?\'?s?\'?\\s+(?:weekend|break)\\b' },
    { kind: 'check', pattern: '^(?!.*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b).*(?:\\b(?:track|golf|tennis|volleyball|(?:foot|basket|base|soft)\\s?ball|soccer|wrestling|swim(?:ming)?|bowling|lacrosse|hockey|cross\\s+country|cheer(?:leading)?|gymnastics|powerlifting|rodeo|ffa|fccla|fbla|deca|hosa|uil|robotics|band|choir|orchestra|jv|varsity|sectionals?|regionals?|state\\s+(?:finals|meet|tournament)|scholastic\\s+bowl|quiz\\s+bowl|field\\s+trip)\\b.*\\b(?:early[\\s-]+(?:dismissal|release|out)|releas\\w*|dismiss\\w*)\\b|\\b(?:early[\\s-]+(?:dismissal|release|out)|releas\\w*|dismiss\\w*)\\b.*\\b(?:track|golf|tennis|volleyball|(?:foot|basket|base|soft)\\s?ball|soccer|wrestling|swim(?:ming)?|bowling|lacrosse|hockey|cross\\s+country|cheer(?:leading)?|gymnastics|powerlifting|rodeo|ffa|fccla|fbla|deca|hosa|uil|robotics|band|choir|orchestra|jv|varsity|sectionals?|regionals?|state\\s+(?:finals|meet|tournament)|scholastic\\s+bowl|quiz\\s+bowl|field\\s+trip)\\b)' },
    { kind: 'delayed_opening', pattern: 'delayed[\\s-]+opening|late[\\s-]+(?:start|arrival|opening)|delayed\\s+start|\\b(?:[1-3]|one|two|three)[\\s-]*(?:hour|hr)s?[\\s-]+(?:delay|late)|\\b(?:30|45|60|90|120)[\\s-]*min(?:ute)?s?[\\s-]+(?:delay|late)' },
    { kind: 'early_dismissal', pattern: 'early[\\s-]+dismissal|early[\\s-]+release|\\b(?:minimum|abbreviated|shortened)\\s+(?:school\\s+)?days?\\b|\\bearly[\\s-]+out\\b|\\bhalf[\\s-]*days?\\b|(?:\\b1/2|½)[\\s-]*day|\\bnoon\\s+(?:dismissal|release)\\b|\\bstudents?\\s+(?:are\\s+|will\\s+be\\s+)?dismissed\\s*(?:@|at)\\s*(?:noon|1[0-2]|1)(?::[0-5]\\d)?(?![\\d:])|\\b(?:dismiss|releas)\\w*\\s+(?:\\w+\\s+){0,3}early\\b|\\bschools?\\s+(?:(?:is|are|will\\s+be)\\s+)?clos(?:e|es|ed|ing)\\s+(?:early\\b|at\\s+(?:noon|1[0-2]|[1-3])(?!\\d))|\\bearly\\s+closing\\b|\\b(?:1[0-2]|noon|1)(?::[0-5]\\d)?\\s*(?:[ap]\\.?m\\.?)?\\s*(?:pm\\s+)?(?:dismissal|release)\\b|\\b(?:dismiss(?:al|es|ed)?|release[ds]?)\\s+at\\s+(?:noon|1[0-2]|1)(?::[0-5]\\d)?(?![\\d:])|\\b(?:dismissal|release)\\s*(?:[-:@]\\s*)?(?:noon|1[0-2]:[0-5]\\d|1:[0-5]\\d)(?!\\d)|\\b(?:schools?|students?)\\s+(?:(?:is|are|get|gets|let|lets)\\s+)?out\\s+early\\b' },
    { kind: 'single_session', pattern: 'single\\s+session' },
    { kind: 'event', pattern: '^(?!.*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b).*\\b(?:(?:returns?|returning|resumes?|re-?opens?|back|first\\s+day)\\b[^,;(]*\\b(?:after|from|following)|before)\\s+(?:\\w+\\s+){0,2}(?:break|recess|vacation|holidays?)\\b' },
    { kind: 'event', pattern: '^(?!.*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b).*(?:\\b(?:break|recess|vacation)\\s+(?:camps?|clubs?|programs?|reading|packets?|trips?|clinics?|practices?|duty|hours|bible|fitness)\\b|\\b(?:break|recess|vacation)\\b(?!\\s*(?:begins?|starts?|ends?)\\b)(?:[^,;:(/]{0,25}?\\b(?:concerts?|part(?:y|ies)|assembl(?:y|ies)|spirit|pajamas?|pj|sing\\W?(?:a\\W?long)?|tournaments?)|[^,;:(/–-]{0,25}?\\b(?:kick\\W?off|homework|grades|meetings?|bash|celebrations?|dances?|rocks|requests?|deadline|carnival|movies?|bingo|social|fundraisers?|challenge|performances?|recitals?|luncheons?|breakfasts?|countdowns?|dress\\w*|send\\W?offs?|hats?|treats?|giveaways?|themes?|crafts?|contests?|raffle|drives?|workshops?|showcase|stor(?:y|ies)|projects?|assignments?|study|tutoring|intensives?))\\b|\\b(?:at|during|extra|longer|bonus)\\s+recess\\b|\\brecess\\s+(?:with|monitors?|volunteers?|duty|buddies|games?|coach)\\b|\\bbrain\\s+breaks?\\b|\\bpre-?\\s?(?:\\w+\\s+)?(?:break|recess|vacation)\\b|\\bbreak\\s*danc|\\bbreak\\s+(?:the|a|an)\\b|\\b(?:indoor|outdoor|lunch|coffee)\\s+(?:and\\s+)?(?:break|recess)\\b)' },
    { kind: 'check', pattern: '^\\W*(?:county\\s+|state\\s+)?fair\\s+holiday\\b' },
    { kind: 'event', pattern: '^(?!.*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b)(?!.*\\bstudent).*(?:\\bholidays?\\b.*\\b(?:concerts?|part(?:y|ies)|shop(?:pe|ping)?|stores?|shows?|programs?|performances?|parades?|luncheons?|lunch|dinners?|breakfasts?|brunch|dances?|assembl(?:y|ies)|recitals?|sing\\W?(?:a\\W?long)?|crafts?|bazaar|market|fairs?|festival|drives?|sales?|grams?|gifts?|cards?|spirit|pajamas?|pj|sweaters?|hats?|attire|themed?|dress|wear|stor(?:y|ies)|storytime|movies?|nights?|trips?|choir|chorus|band|orchestra|plays?|musical|cookies?|bake|food|feasts?|toys?|doors?|decorat\\w*|contests?|greetings?|celebrations?|social|mixer|tournaments?|classic|games?|fundraisers?|raffle|pictures?|photos?|boutique|open\\s+house|meetings?|workshops?|camps?)\\b|\\b(?:concerts?|part(?:y|ies)|shop(?:pe|ping)?|stores?|shows?|programs?|performances?|parades?|luncheons?|lunch|dinners?|breakfasts?|brunch|dances?|assembl(?:y|ies)|recitals?|sing\\W?(?:a\\W?long)?|crafts?|bazaar|market|fairs?|festival|drives?|sales?|grams?|gifts?|cards?|spirit|pajamas?|pj|sweaters?|hats?|attire|themed?|dress|wear|stor(?:y|ies)|storytime|movies?|nights?|trips?|choir|chorus|band|orchestra|plays?|musical|cookies?|bake|food|feasts?|toys?|doors?|decorat\\w*|contests?|greetings?|celebrations?|social|mixer|tournaments?|classic|games?|fundraisers?|raffle|pictures?|photos?|boutique|open\\s+house|meetings?|workshops?|camps?)\\b.*\\bholidays?\\b|\\bhappy\\s+holidays|\\bholidays?\\s+around\\b)' },
    { kind: 'event', pattern: '^(?!.*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b)(?!.*\\b(?:spring|winter|fall|summer|thanksgiving|christmas|holidays?|easter|february|april|mid-?\\s?winter|students?|district)\\b).*\\b(?:reward|pbis|incentive|popcorn|earned|earn|golden|glow|bubble|class|grade|party|positive|behavior|attendance|snack|principal\'?s?|weather|water|bathroom|sensory|movement|coffee|study|commercial|lucky|big|structured|active|playworks|equipment)\\b.*\\b(?:recess|break|vacation)\\b' },
    { kind: 'event', pattern: '^(?!.*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b)(?!.*\\b(?:dismiss\\w*|release\\w*|closed|closes|off|out|last\\s+day)\\b).*\\b(?:break|recess|vacation)\\b.*\\b(?:food|meals?|box(?:es)?|child\\s?care|day\\s?care|sign\\W?ups?|registration|turn\\W?in|pick\\W?up|chromebooks?|devices?|materials|report\\s+cards?|go(?:es)?\\s+home|sent\\s+home|beach\\s+day|fun\\s+day|calendar|bags?|backpacks?|donations?|collection|orders?|library|books?|open\\s+gym|practice|conditioning|weights|lessons?|tutorials?|academy|trip)\\b' },
    { kind: 'event', pattern: '^(?!.*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b)(?!.*\\b(?:dismiss\\w*|release\\w*|closed|closes|off|out|last\\s+day)\\b).*\\b(?:food|meals?|box(?:es)?|child\\s?care|day\\s?care|sign\\W?ups?|registration|turn\\W?in|pick\\W?up|chromebooks?|devices?|report\\s+cards?|go(?:es)?\\s+home|sent\\s+home|beach\\s+day|fun\\s+day|backpacks?|donations?|collection|orders?|open\\s+gym|practice|conditioning)\\b.*\\b(?:break|recess|vacation)\\b' },
    { kind: 'break', pattern: '^(?=.*\\b(?:recess|break|vacation)\\b)(?!.*\\b(?:boards?|varsity|jv|guides?|drives?|approv\\w*|discuss\\w*|pictures?|sports?|\\w*ball|soccer|golf|track|tennis|wrestling|band|choir|clubs?|pto|pta|forms?|camps?|dismiss\\w*)\\b)(?:[a-z\'.&]+\\s+){0,2}?(?:[^a-z0-9]*(?:at|fair|not|in|session|on|off|out|for|of|and|the|a|to|thru|through|from|is|are|be|will|all|our|begins?|beginning|starts?|starting|ends?|ending|first|last|day|days|week|long|weekend|school|schools|district|districtwide|wide|division|campus|campuses|offices?|buildings?|closed|classes|students?|staff|teachers?|faculty|employees?|\\d+|\\d+(?:st|nd|rd|th)|jan\\w*|feb\\w*|mar(?:ch)?|apr\\w*|may|june?|july?|aug\\w*|sept?\\w*|oct\\w*|nov\\w*|dec\\w*|mon\\w*|tues?\\w*|wed\\w*|thu\\w*|fri\\w*|spring|winter|fall|autumn|summer|mid|midwinter|thanksgiving|christmas|holidays?|easter|passover|new|years?|year\'s|president\'?s?|presidents\'|good|memorial|labor|columbus|mlk|martin|luther|king|jr|birthday|teachers\'|convention|student|semester|quarter|trimester|recess|break|vacation|observed|isd|cisd|usd|noon|dismissal|early|release|half|k|public|county|city|township|central|unified|independent)(?![a-z0-9]))+[^a-z0-9]*$|^(?=.*\\b(?:recess|break|vacation)\\b).*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b' },
    { kind: 'check', pattern: '\\b(?:recess|break|vacation)\\b' },
    { kind: 'check', pattern: '\\bno[\\s-]+school\\W+(?:for\\s+)?(?:pre-?k|preschool|kinder\\w*|grades?|(?:elementary|middle|high)\\s+schools?|\\d+(?:st|nd|rd|th)\\s+grade)\\b|\\bno\\s+(?:pre-?k|preschool|kindergarten)\\b|\\b(?:early\\s+childhood|pre-?k|preschool|kindergarten)\\b\\W{0,3}no[\\s-]+(?:school|classes)\\b|\\bhead\\s+start\\b.*\\bno[\\s-]+(?:school|classes)\\b|\\bno[\\s-]+(?:school|classes)\\b.*\\bhead\\s+start\\b' },
    { kind: 'closed', pattern: '\\b(?:students?\\s*(?:/|&|and|,)\\s*(?:teacher|staff|faculty|employee)s?\'?s?|(?:teacher|staff|faculty|employee)s?\'?s?\\s*(?:/|&|and|,)\\s*students?)\\s+holidays?\\b(?=\\s*(?:$|[-–—:;,/()|&*.!]|for\\s+(?:students?|staff|all|teachers?|everyone)\\b|observ|no[\\s-]+school|schools?\\s+closed|begins?\\b|starts?\\b|weekend\\b))' },
    { kind: 'event', pattern: '^(?!.*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b).*\\b(?:staff|teachers?|faculty)\\b.*\\b(?:development|in-?service)\\b.*\\b(?:committee|meetings?)\\b' },
    { kind: 'check', pattern: '^(?!.*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b).*\\b(?:staff\\s+development|in-?service)\\b(?!\\s+days?\\b).*\\d:\\d\\d' },
    { kind: 'event', pattern: '^\\W*(?:adult|community|driver\'?s?\'?|night|evening|saturday|sunday|religious|summer)\\s+(?:ed(?:ucation)?|school|classes)\\b.{0,8}\\bno[\\s-]+(?:school|classes)\\b' },
    { kind: 'check', pattern: '^(?!.*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b).*\\b(?:(?:before|after)\\b.{0,20}\\b(?:care|programs?|school)|ymca|child\\s?care|day\\s?care|latchkey|extended\\s+(?:day|care))\\b.*\\bclosed\\b' },
    { kind: 'check', pattern: '^(?!.*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b)(?!.*\\bschools?\\b(?!\\s+office)).*\\boffices?\\s*[-–—:]\\s*closed\\b' },
    { kind: 'no_school_students', pattern: 'no[\\s-]+school\\s+for\\s+students|students?\\s+do\\s+not\\s+report|staff\\s+(only|development|in-?service)|professional\\s+development\\s+day|\\bno\\s+students?\\b|\\b(?:student|pupil)[\\s-]*free\\s+day|\\bnon-?\\s*(?:student|instructional|attendance|school)\\s+day|\\bstudents?\\s+(?:day\\s+)?off\\b(?![\\s-]*(?:campus|site))|\\bstudents?\\s+holidays?\\b(?=\\s*(?:$|[-–—:;,/()|&*.!]|for\\s+(?:students?|staff|all|teachers?|everyone)\\b|observ|no[\\s-]+school|schools?\\s+closed|begins?\\b|starts?\\b|weekend\\b))|\\b(?:teacher|staff|faculty|employee)s?\'?s?\\s+(?:only\\s+)?(?:work\\s*days?|planning\\s+days?|prep(?:aration)?\\s+days?|in-?service)\\b|\\bin-?service\\s+days?\\b|\\b(?:schools?|classes|students?)\\s+(?:(?:is|are|will\\s+be)\\s+)?not\\s+in\\s+(?:session|attendance|school)\\b' },
    { kind: 'event', pattern: '^(?!.*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b).*\\b(?:library|libraries|registration|enrollment|applications?|store|shop|pool|gym|gymnasium|playground|field|track|courts?|stadium|parking|lot|cafeteria|kitchen|clinic|window|portal|survey|lottery|sign-?ups?|sales?|nominations?|voting|polls?|orders?|road|street|entrance|theater|auditorium|center|museum)\\b.*\\bclos(?:ed|es|ing)\\b' },
    { kind: 'check', pattern: '^(?!.*\\b(?:no[\\s-]+school|schools?\\s+closed)\\b)(?!.*\\bschools?\\b).*\\boffices?\\s+(?:(?:is|are|will\\s+be)\\s+)?closed\\b' },
    { kind: 'closed', pattern: 'schools?(?:\\s*(?:,|and|&|/)\\s*(?:(?:all|district|administrative)\\s+)*(?:offices?|buildings?|facilities))*\\s+(?:(?:is|are|will\\s+be)\\s+)?clos(?:ed|ing|ure)|no[\\s-]+(?:school|classes)\\b|\\b(?:schools?|classes)\\s+(?:(?:is|are)\\s+)?cancel+ed|(?:^|[-–—:,;(*!/&]\\s*|\\b(?:day|holiday|all|district(?:wide)?|buildings?|campus(?:es)?|elementary|middle|high|academy|is|are|be|friday|monday)\\s+)closed\\b|\\bholidays?\\b(?=\\s*(?:$|[-–—:;,/()|&*.!]|for\\s+(?:students?|staff|all|teachers?|everyone)\\b|observ|no[\\s-]+school|schools?\\s+closed|begins?\\b|starts?\\b|weekend\\b))' },
    { kind: 'last_day', pattern: '\\blast\\s+(?:student\\s+)?day\\s+(?:of\\s+(?:the\\s+)?(?:school|classes)|for\\s+(?:all\\s+)?students)\\b|\\bstudents?\'?\\s+last\\s+day\\b|\\blast\\s+student\\s+day\\b|\\bschool\\s+(?:year\\s+)?ends\\b(?!\\s*(?:at|@))' },
    { kind: 'first_day', pattern: 'first\\s+day\\s+(?:of\\s+(?:school|classes)|for\\s+(?:all\\s+)?students)\\b|\\bschools?\\s+opens?\\s+for\\s+(?:all\\s+)?(?:students|the\\s+(?:school\\s+)?year)\\b|\\bfirst\\s+(?:student\\s+)?day\\s+(?:of\\s+the\\s+school|of\\s+school)\\b|\\bstudents?\'?\\s+first\\s+day\\b|\\bfirst\\s+student\\s+day\\b|\\b(?:school|classes)\\s+(?:year\\s+)?(?:begins?|starts?)\\b(?!\\s+(?:at|late|after|early|on\\s+time))|\\b1st\\s+(?:student\\s+)?day\\s+(?:of\\s+(?:school|classes)|for\\s+(?:all\\s+)?students)\\b|^\\W*schools?\\s+opens\\W*$|\\bopening\\s+day\\s+(?:for|of)\\s+(?:all\\s+)?(?:students|school)\\b|^\\W*(?:all\\s+)?students?\\s+report(?:\\s+to\\s+school)?\\W*$' },
    { kind: 'check', pattern: '^(?!.*\\b(?:pictures?|photos?|test\\w*|exams?|games?|meets?|field|retakes?|immuniz\\w*|vaccin\\w*|hearing|vision|assessments?|schools?\\s+open|in\\s+session|regular|full|staar|njsla|sbac|state|act|sat|psat)\\b).*\\bmake[\\s-]*up\\s+days?\\b' },
    { kind: 'check', pattern: '^(?!.*\\bstudents?\\b).*\\b(?:teachers?|staff|faculty)\\s+(?:only\\s+)?(?:returns?|reports?|back)\\b|\\bholidays?\\b|\\bdismissal\\b|\\bclos(?:ed|ure)\\b|\\bday\\s+off\\b|\\bp\\.?d\\.?\\s+day\\b|^\\W*p\\.?d\\.?\\W*$|\\bprofessional\\s+(?:development|learning)\\b|\\bin-?service\\b|\\bwork\\s*days?\\b|\\b(?:records?|grading|planning|institute|comp(?:ensation)?|exchange|flex|furlough)\\s+days?\\b|\\b(?:parent|teacher)\\S*\\s+conference\\s+days?\\b|\\bnjea\\b|\\bteachers?\'?\\s+convention\\b|\\b(?:remote|virtual|distance|digital|asynchronous)[\\s-]+(?:learning|instruction)[\\s-]+days?\\b|\\b(?:remote|virtual|distance|asynchronous)\\s+(?:learning|instruction|days?)\\b|\\bannual\\s+leave\\b|\\b(?:s\\.?i\\.?p\\.?|school\\s+improvement)\\s+(?:half\\s+)?days?\\b|\\be-?learning\\b|\\bsuperintendent\'?s?\'?\\s+conference\\s+days?\\b|\\bact\\s+80\\b|\\b(?:day|friday)\\s+after\\s+thanksgiving\\s*$|\\bintersession\\b|\\bprofessional\\s+days?\\b|\\b(?:staff|teacher|faculty)\\s+p\\.?d\\b|\\b(?:cyber|flexible\\s+instruction(?:al)?|f\\.?i\\.?d\\.?|rating)\\s+days?\\b|\\b(?:flexible|remote|cyber)\\s+instruction\\b|\\bno\\s+(?:pre-?k|k|\\d+(?:st|nd|rd|th))\\s+(?:grade\\s+)?(?:classes|school)\\b|(?:^|[-–—:]\\s*)mardi\\s+gras(?:\\s+(?:day|holiday))?\\s*$|\\b(?:teachers?\'?s?|county|regional)\\s+institute\\b|\\b(?:a\\.?m\\.?i\\.?|n\\.?t\\.?i\\.?)\\s+days?\\b|^\\W*(?:county\\s+|state\\s+)?fair\\s+day\\b|\\b(?:mlk|m\\.l\\.k\\.|martin\\s+luther\\s+king(?:,?\\s+jr\\.?)?|president\'?s?\'?|veterans?\'?s?|labor|memorial|columbus)\\s+day\\s+observ\\w+\\b|\\bstudents?\\s+(?:do|will|are|should)\\s+not\\s+(?:attend|report|come|required)\\b|\\bstudents?\\s+(?:are\\s+)?dismissed\\b|\\bhalf[\\s-]*day\\s+sessions?\\b' },
    { kind: 'check', pattern: '\\b(?:emergency|snow|weather|inclement|storm|hurricane|calamity)\\b.{0,25}\\bmake[\\s-]*up\\b|\\bmake[\\s-]*up\\b.{0,25}\\b(?:emergency|snow|weather|inclement|storm|hurricane|calamity)\\b|\\b(?:snow|weather|storm|hurricane|calamity)\\s+days?\\b(?!.*\\b(?:concerts?|part(?:y|ies)|shop(?:pe|ping)?|stores?|shows?|programs?|performances?|parades?|luncheons?|lunch|dinners?|breakfasts?|brunch|dances?|assembl(?:y|ies)|recitals?|sing\\W?(?:a\\W?long)?|crafts?|bazaar|market|fairs?|festival|drives?|sales?|grams?|gifts?|cards?|spirit|pajamas?|pj|sweaters?|hats?|attire|themed?|dress|wear|stor(?:y|ies)|storytime|movies?|nights?|trips?|choir|chorus|band|orchestra|plays?|musical|cookies?|bake|food|feasts?|toys?|doors?|decorat\\w*|contests?|greetings?|celebrations?|social|mixer|tournaments?|classic|games?|fundraisers?|raffle|pictures?|photos?|boutique|open\\s+house|meetings?|workshops?|camps?)\\b)' },
    { kind: 'check', pattern: '(?:^|[-–—:]\\s*)(?:labor\\s+day|columbus\\s+day|indigenous\\s+peoples?\'?s?\\s+day|veterans?\'?s?\\s+day|thanksgiving(?:\\s+day)?|christmas(?:\\s+(?:day|eve))?|new\\s+year\'?s?\'?(?:\\s+(?:day|eve))?|(?:(?:the\\s+)?(?:rev(?:erend|\\.)?\\s+)?dr\\.?\\s+)?martin\\s+luther\\s+king(?:,?\\s+jr\\.?)?(?:\'s)?(?:\\s+(?:day|birthday))?|m\\.?\\s?l\\.?\\s?k(?:ing\\b|\\.?)(?:,?\\s+jr\\.?)?(?:\'s)?(?:\\s+(?:day|birthday))?|president\'?s?\'?\\s+day|washington\'?s\\s+birthday|good\\s+friday|easter\\s+monday|memorial\\s+day|juneteenth|independence\\s+day|rosh\\s+hashan?ah?|yom\\s+kippur|eid(?:[\\s-]+(?:al|ul)[\\s-]+\\w+)?|diwali|lunar\\s+new\\s+year|passover|election\\s+day|c[eé]sar\\s+ch[aá]vez\\s+day|lincoln\'?s\\s+birthday|patriots\'?\\s+day|nevada\\s+day|(?:casimir\\s+)?pulaski\\s+day)(?:\\s*(?:/|&|and|-|–)\\s*(?:labor\\s+day|columbus\\s+day|indigenous\\s+peoples?\'?s?\\s+day|veterans?\'?s?\\s+day|thanksgiving(?:\\s+day)?|christmas(?:\\s+(?:day|eve))?|new\\s+year\'?s?\'?(?:\\s+(?:day|eve))?|(?:(?:the\\s+)?(?:rev(?:erend|\\.)?\\s+)?dr\\.?\\s+)?martin\\s+luther\\s+king(?:,?\\s+jr\\.?)?(?:\'s)?(?:\\s+(?:day|birthday))?|m\\.?\\s?l\\.?\\s?k(?:ing\\b|\\.?)(?:,?\\s+jr\\.?)?(?:\'s)?(?:\\s+(?:day|birthday))?|president\'?s?\'?\\s+day|washington\'?s\\s+birthday|good\\s+friday|easter\\s+monday|memorial\\s+day|juneteenth|independence\\s+day|rosh\\s+hashan?ah?|yom\\s+kippur|eid(?:[\\s-]+(?:al|ul)[\\s-]+\\w+)?|diwali|lunar\\s+new\\s+year|passover|election\\s+day|c[eé]sar\\s+ch[aá]vez\\s+day|lincoln\'?s\\s+birthday|patriots\'?\\s+day|nevada\\s+day|(?:casimir\\s+)?pulaski\\s+day))?(?:\\s*\\(?\\s*observed\\s*\\)?)?\\s*$' }
  ];

  /**
   * What a calendar entry means — decided from its title and nothing else.
   *
   * The description used to count too, and it cost us a real wrong answer.
   * Clarksville's theatre evening, "All The Ways the World Will End But Not
   * You", came with a description that was a slab of pasted Microsoft Word
   * markup; buried in the stylesheet was "page-break", which matched the
   * rule for a school break. The app would have told a parent their child
   * had the day off to watch a play.
   *
   * Descriptions are whatever somebody pasted in. The title is the entry.
   * Missing a closing that was only ever mentioned in the description is a
   * miss; inventing one is a parent keeping a child at home.
   */
  function eventKind(rules, summary) {
    const list = (rules && rules.eventKinds && rules.eventKinds.length) ? rules.eventKinds : DEFAULT_KINDS;
    const hay = String(summary || '').toLowerCase().replace(/[\u2018\u2019]/g, "'");
    for (const r of list) {
      try { if (new RegExp(r.pattern).test(hay)) return r.kind; } catch (e) { /* skip a bad rule */ }
    }
    return 'event';
  }

  function cleanTitle(rules, summary) {
    let s = String(summary || '');
    const pats = (rules && rules.titlePrefixes) || [];
    for (const p of pats) {
      try { s = s.replace(new RegExp(p, 'i'), ''); } catch (e) { /* skip a bad rule */ }
    }
    return s.trim();
  }

  // ================================================================ ids

  function slug(s) {
    return String(s || '').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 40);
  }

  /**
   * A guess at what kind of school this is, from its name alone.
   *
   * Only used for a district whose pages nobody has read. It is a guess and
   * it is treated as one: nothing that matters hangs off it, because a
   * district read this way has no bell times to attach to a level anyway.
   */
  function guessLevel(name) {
    const raw = cleanSectionName(name);
    const n = raw.toLowerCase();
    if (/pre-?k|preschool|early (learning|childhood)|kindergarten/.test(n)) return 'preschool';
    if (/\bhigh\b|senior\b/.test(n)) return 'high';
    if (/\bmiddle\b|junior|\bjr\b|intermediate/.test(n)) return 'middle';
    if (/\belementary\b|primary/.test(n)) return 'elementary';
    // Districts abbreviate their own schools and expect parents to know:
    // BHS, BMS, BES. The initial is the town; the rest is the level.
    const m = /^[A-Z]{1,4}(HS|MS|ES|JHS|JH)$/.exec(raw.replace(/[^A-Za-z]/g, ''));
    if (m) {
      if (m[1] === 'HS') return 'high';
      if (m[1] === 'MS' || m[1] === 'JHS' || m[1] === 'JH') return 'middle';
      if (m[1] === 'ES') return 'elementary';
    }
    return '';
  }

  /**
   * A district names its calendars for its own staff: "BHS Events",
   * "Lincoln Elementary Calendar". The trailing word is noise on a list of
   * schools a parent is picking from.
   */
  function cleanSectionName(name) {
    return String(name || '')
      .replace(/\s*[-–—]?\s*\b(events?|calendar|activities|athletics?)\s*$/i, '')
      .replace(/\s+/g, ' ')
      .trim() || String(name || '').trim();
  }

  /**
   * Which section is the whole district rather than one school. Some call it
   * "District", some after themselves: "Robinson ISD", "Robinson Schools",
   * "RISD". Read as a school, its holidays would be that "school's" alone.
   */
  function isDistrictSection(name, info) {
    // "District Athletics": a team's early release is not everybody's.
    if (/\b(athletics?|sports?)\b/i.test(String(name || ''))) return false;
    if (/^\s*(parish|county|system|corporation|township|town|city|borough)([ -]?wide)?(\s+(school|schools|academic|master))?\s+calendar\s*$/i.test(String(name || ''))) return true;
    const n = cleanSectionName(name).toLowerCase().replace(/[^a-z0-9 ]+/g, ' ').replace(/\b20\d\d( (20)?\d\d)?\b/g, ' ').replace(/\s+/g, ' ').trim();
    if (!/\b(elementary|middle|high|academy|primary|intermediate|preschool|pre k|kindergarten|sports?|athletics?|board|pt[oa])\b/.test(n)) {
      const full = String((info && info.name) || '').toLowerCase().replace(/[^a-z0-9 ]+/g, ' ').replace(/\s+/g, ' ').trim();
      if (/\b(c?isd|usd|unified|public schools|school (system|department)|(county|city|township|area|community|consolidated|independent) schools)\b/.test(n)) return true;
      if (n && full && (n === full || (full.indexOf(n + ' ') === 0 && /^((public|independent|unified|community|consolidated|city|county|township|area|central) )*(schools?|isd|cisd|usd|csd|sd)\b/.test(full.slice(n.length + 1))))) return true;
      if (full && /\bschools$/.test(n) && full.indexOf(n.replace(/ schools$/, '')) === 0) return true;
      if (n.length > 2 && !/^[a-z]{1,4}(hs|ms|es|jh|jhs)$/.test(n) && n === full.split(' ').map((w) => w.charAt(0)).join('')) return true;
      if (/^((academic|student|school|master|general|important|key|all|family)( year)?( (dates|days))?|dates to remember|(days off|no school( days?)?|(school )?(holidays?|breaks?))( (and )?(days off|no school( days?)?|holidays?|breaks?))*|(news|district|school)( and)? events?|all campuses|(school )?(closings?|closures?|delays?)( (and|or) (closings?|closures?|delays?))?|central office|administration)?$/.test(n)) return true;
    }
    return /\b(district|districtwide|all schools|division)\b/i.test(String(name || '')) ||
           /^\s*(events|calendar|main|(school\s+)?holidays?|no\s+school)(\s+calendar)?\s*$/i.test(String(name || ''));
  }

  /**
   * A calendar that belongs to no school: "Athletic", "PTO Calendar", "Food
   * Services". Its dates are still read, but a parent should not be offered
   * it as somewhere their child goes.
   */
  function isNotSchool(name) {
    return /^(district\s+)?(athletics?|sports?|(foot|basket|base|soft|volley)ball|soccer|wrestling|curriculum|board meetings?|(board )?agendas?|fine arts|(the )?arts|music|band|choir|theat(er|re)|drama|clubs?|activities|student activities|p\.?t\.?[aos]\.?|parents?|boosters?|board( of (education|trustees))?|school board|transportation|bus(es)?|food services?|nutrition( services)?|cafeteria|menus?|lunch|technology|human resources|staff|professional development|special (education|services)|student services|counsel(l)?ing|librar(y|ies)|community( education)?|testing|assessments?|holidays?|no school)$/i
      .test(cleanSectionName(name)) || /\b(athletics?|sports?)(\s+(calendar|events?|schedule))?\s*$/i.test(String(name || ''));
  }

  /** "Elementary Schools", "High Schools": a calendar for one level, and not a school. */
  function isGroup(name) {
    return /^(all )?(elementary|middle|high|secondary|primary|intermediate)( and (elementary|middle|high))? schools$/i.test(cleanSectionName(name));
  }

  // ================================================================ fetch

  // One bar of signal can leave a request hanging for minutes.
  async function get(url, as) {
    const stop = global.AbortController ? new AbortController() : null;
    const timer = stop ? setTimeout(() => stop.abort(), 20000) : 0;
    try {
      const r = await fetch(url, { mode: 'cors', credentials: 'omit', signal: stop ? stop.signal : undefined });
      if (!r.ok) throw new Error(url + ' returned ' + r.status);
      return await r[as]();
    } finally { clearTimeout(timer); }
  }
  const getJson = (url) => get(url, 'json');
  const getText = (url) => get(url, 'text');

  /** The district's calendar sections. One per school, plus a districtwide one. */
  async function fetchSections(orgId) {
    // page_no far past the end: the sections come back in the summary, and
    // the twenty events we would otherwise download do not.
    const j = await getJson(API + '/' + orgId + '/cms/events?page_no=9999');
    return ((j.meta && j.meta.sections) || []).map((s) => ({
      id: String(s.id), name: String(s.name || '').trim(), slug: s.slug || ''
    })).filter((s) => s.name);
  }

  // Raised when what a saved copy says would come out differently if it were
  // read again. A copy from an older reader is replaced as soon as there is a
  // connection, whatever its age.
  const READER = 2;

  // The kinds that make a calendar a school calendar. As in engine.js.
  const SCHEDULE_KINDS = ['closed', 'break', 'early_dismissal', 'single_session',
                          'delayed_opening', 'no_school_students', 'first_day', 'last_day'];
  // What an earlier copy is held to: "Professional Day" is not to turn into "open" either.
  const HELD_KINDS = SCHEDULE_KINDS.concat('check');
  const OFF_KINDS = ['closed', 'break', 'no_school_students'];

  /** A whole calendar, not the first half of one or somebody's sign-in page. */
  function isWhole(text) {
    return /BEGIN:VCALENDAR/.test(text) && /END:VCALENDAR\s*$/.test(text);
  }

  // ================================================================ build

  /**
   * Builds the same shape of information file the stored district uses, so
   * the answer engine cannot tell the difference. The parts that need a
   * crawl - bell times, office numbers, page text - come back empty, and the
   * engine already says it does not know rather than inventing them.
   *
   * @param info   {orgId, name, shortName, url, timeZone} as far as known
   * @param rules  window.RULES, for what a calendar entry means
   * @param onStep optional progress callback, for a screen that says what it
   *               is doing while a parent waits
   * @param now    the time, for a test
   */
  async function build(info, rules, onStep, now) {
    const step = onStep || function () {};
    const orgId = info.orgId;

    step('Finding the schools');
    const sections = await fetchSections(orgId);
    if (!sections.length) throw new Error('That district publishes no calendar.');

    const districtSections = sections.filter((s) => isDistrictSection(s.name, info));
    const schoolSections = sections.filter((s) => !isDistrictSection(s.name, info));

    const schools = schoolSections.filter((s) => !isNotSchool(s.name) && !isGroup(s.name)).map((s) => {
      const label = cleanSectionName(s.name);
      return {
        id: slug(s.name),
        name: label,
        shortName: label,
        level: guessLevel(s.name),
        aliases: [label.toLowerCase(), s.name.toLowerCase()].filter((v, i, a) => a.indexOf(v) === i),
        orgId: null,
        host: '',
        url: '',
        sectionId: s.id
      };
    });

    // One request per calendar: the district's own first, then each
    // school's. A few at a time rather than all at once - a large district
    // has a hundred schools, and a hundred simultaneous requests is both
    // rude to a service that costs nobody anything to use and liable to be
    // throttled by the phone's own browser.
    step('Reading the calendar');
    const wanted = districtSections.concat(schoolSections);
    const feeds = [];
    const AT_ONCE = 6;
    for (let i = 0; i < wanted.length; i += AT_ONCE) {
      const batch = wanted.slice(i, i + AT_ONCE);
      const got = await Promise.all(batch.map(async (s) => {
        // Twice, because a day off missing from here is a wrong "open" later.
        for (let tries = 0; tries < 2; tries++) {
          try {
            const t = await getText(API + '/' + orgId + '/cms/events/generate_ical?section_ids=' + s.id);
            if (isWhole(t)) return { section: s, text: t };
          } catch (e) { /* once more */ }
        }
        return { section: s, text: '' };
      }));
      for (const g of got) feeds.push(g);
      if (wanted.length > AT_ONCE) {
        step('Reading the calendar (' + Math.min(i + AT_ONCE, wanted.length) + ' of ' + wanted.length + ')');
      }
    }

    // Without the district's own calendar every day off it lists would be
    // answered "open". One school's is worth going on without: that school's
    // days are then not known, and it is asked again next time.
    const failed = (f) => !f.text;
    if (feeds.every(failed) || feeds.some((f) => failed(f) && isDistrictSection(f.section.name, info))) {
      throw new Error('The calendar could not be read.');
    }
    return assemble(info, rules, schools, feeds, now || new Date());
  }

  /** The phone's own zone, for a district that does not say: it is probably near. */
  function nearbyZone() {
    let here = '';
    try { here = Intl.DateTimeFormat().resolvedOptions().timeZone || ''; } catch (e) { /* none */ }
    return /^(America|US)\/|^Pacific\/Honolulu$/.test(here) ? here : 'America/New_York';
  }

  /** "Early Dismissal - Elementary", "No School for Grades 9-12": not everybody's. */
  function forSome(title, districtWide, names) {
    const t = String(title || '').toLowerCase().replace(/[\u2018\u2019]/g, "'");
    if (districtWide && names && names.test(t)) return true;
    if (/\b(all (schools|students|grades)|district ?-?wide|k ?(-|to|through) ?12|p(re-?)?k ?(-|to|through) ?12)\b/.test(t) || /elementary.*middle.*high/.test(t)) return false;
    if (/\b(seniors?|juniors?(?! high)|sophomores?|freshm[ae]n|p(re-?)?k|[34] ?k|t-?k|ec(s?e)?|early childhood|head start|preschool\w*|kinder(garten\w*)?|transitional k|gr(ades?|\.)? ?(k|\d)[\w-]*|k ?(-|\u2013|to|through) ?\d|(for|only) \d+(st|nd|rd|th))\b|\b\d+(st|nd|rd|th)( ?(&|and|,|-) ?\d+(st|nd|rd|th))* grades?\b/.test(t)) {
      return !/\b(first|last) (student )?day\b/.test(t);
    }
    // "No School - ES", "No School Elem", "No School (6-12)", "HS Late Start"
    if (districtWide && /\b(es|ms|hs|elem|jh|jhs|shs)\b|\((k|pre-?k|[1-9]) ?(-|\u2013) ?(5|6|8|12|[1-9])\)/.test(t)) return !/\((k|pre-?k) ?(-|\u2013) ?12\)/.test(t);
    if (!districtWide) return false;
    if (/\b(elementary|middle|high|primary|intermediate|secondary)\b/.test(t)) return true;
    // "No School K", "Late Start 9-12", "No School - 9th, 10th, 12th". Not
    // "March 9-12", or "from 9-12".
    if (!/\b(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.? \d|\d[/:]\d|\d ?(am|pm|a\.m|p\.m)\b/.test(t) &&
        /\bschool k$|(^|[\s(,:-])(k|[1-9]) ?[-\u2013] ?(5|6|7|8|12)(?![\d-])|\b\d+(st|nd|rd|th)( ?(,|&|and|\/|-) ?(and )?\d+(st|nd|rd|th))+/.test(t)) return true;
    // "RHS Homecoming - Early Release": the town's initial, then the level.
    const raw = String(title || ''), caps = !/[a-z]/.test(raw);
    return (caps ? /\b(?!YES\b)[A-Z]{1,2}(HS|MS|ES|JHS)\b/ : /\b(?!YES\b)[A-Z]{1,3}(HS|MS|ES|JHS|JH)\b/).test(raw);
  }

  /** Finds one of the district's schools in a title: "Lincoln School Closed - Polling Place". */
  function schoolNames(schools, info) {
    const common = /^(the|of|at|and|school|schools|district|public|township|city|county|high|middle|elementary|primary|intermediate|junior|senior|academy|preschool|early|learning|childhood|center|campus|north|south|east|west|new|day|spring|summer|winter|fall|holiday|holidays|events?|calendar|staff|family|independence|liberty|memorial|veterans|heritage|community|central|isd|jr|martin|luther|king|mlk)$/;
    const words = (s) => String(s || '').toLowerCase().replace(/[^a-z0-9' ]+/g, ' ').split(' ').filter(Boolean);
    const ours = new Set(words(info && info.name)), found = new Set();
    for (const s of schools) {
      const all = words(s.name);
      while (all.length && common.test(all[all.length - 1])) all.pop();
      if (all.some((w) => !common.test(w) && !ours.has(w) && w.length > 2)) found.add(all.join(' '));
    }
    const alt = [...found].sort((a, b) => b.length - a.length || (a < b ? -1 : 1)).map((n) => n.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('|');
    return alt ? new RegExp("(?:^|[^a-z0-9'])(?:" + alt + ")(?![a-z0-9]|'s|s'| (?:day|birthday|holiday|jr|week)(?![a-z]))") : null;
  }

  const MONTHS = ['jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', 'nov', 'dec'];
  const plus = (day, n) => iso(addDaysIso(parseIcsDate(day.replace(/-/g, '')), n));
  const weekdayOf = (day) => new Date(day + 'T12:00:00Z').getUTCDay();
  const sameReaders = (a, b) => a.scope === 'district' || b.scope === 'district' || a.schoolIds.some((id) => b.schoolIds.indexOf(id) >= 0);

  /**
   * A break entered on one day, with the rest of it in words: "Winter Break
   * Begins" on the 21st and "Classes Resume" on the 4th, or "Winter Break
   * (Dec. 21 - Jan. 1)". Taken as written, every day in between would be a
   * normal school day.
   */
  const LAST_BEFORE = /\blast (school |student |full )?day (of school |of classes )?before (the )?(\w+ ){0,2}(break|recess|vacation|holidays)\b/;

  function spanBreaks(calendar) {
    const added = [];
    for (const e of calendar) {
      const t = e.rawTitle.toLowerCase();
      if (e.date !== e.endDate || !/\b(break|recess|vacation|intersession|holidays?|no school|schools? closed)\b/.test(t) || e.kind === 'event' && !/\b(break|recess|vacation|holidays?) (begins?|starts?)\b/.test(t) && !LAST_BEFORE.test(t)) continue;

      let to = '';
      const m = /\b(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.? (\d{1,2})(?:st|nd|rd|th)?(?:,? 20\d\d)? ?(?:-|\u2013|\u2014|to|through|thru) ?(?:(?:mon|tue|wed|thu|fri|sat|sun)[a-z]*\.?,? )?(?:(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.? )?(\d{1,2})(?!\d)/.exec(t) ||
                /\b(\d{1,2})\/(\d{1,2})(?:\/(?:20)?\d\d)? ?(?:-|\u2013|\u2014|to|through|thru) ?(?:(?:mon|tue|wed|thu|fri|sat|sun)[a-z]*\.?,? )?(\d{1,2})\/(\d{1,2})(?!\d)/.exec(t);
      if (m) {
        const mon = (x) => (/^\d/.test(x) ? +x : MONTHS.indexOf(x) + 1);
        const m1 = mon(m[1]), m2 = m[3] ? mon(m[3]) : m1, y = +e.date.slice(0, 4);
        const a = iso({ y: y, m: m1, d: +m[2] }), z = iso({ y: m2 < m1 ? y + 1 : y, m: m2, d: +m[4] });
        if (e.date >= a && z > e.date && z <= plus(e.date, 24)) to = z;
        else if (e.date < a && dayGap(a, e.date) <= 7 && z >= a && z <= plus(a, 24) && e.kind === 'break') {
          // "Spring Break March 22-26", put on the Friday before it.
          added.push(Object.assign({}, e, { date: a, endDate: z, fixed: true }));
          e.kind = 'event'; e.fixed = true;
          continue;
        }
      }

      // "Early Dismissal - Winter Break Begins": it begins when they go home.
      const begins = /\b(break|recess|vacation|holidays?)\b.{0,12}\b(begins?|starts?)\b|\b(begins?|start|starts|first day) (of )?(\w+ ){0,2}(break|recess|vacation|holidays)\b/.test(t);
      const after = e.kind === 'early_dismissal' || e.kind === 'single_session' || /\b(begins?|starts?) (at|after)\b/.test(t) || LAST_BEFORE.test(t);
      if (after && e.kind === 'break') { e.kind = 'event'; e.fixed = true; }
      // "Spring Break", on the Monday and on no other day: nobody has a break
      // of one day by that name.
      const sameName = (x) => x.rawTitle.toLowerCase().replace(/[^a-z]+/g, ' ').trim() === t.replace(/[^a-z]+/g, ' ').trim();
      const lone = !to && !begins && (e.kind === 'break' || e.kind === 'check') && weekdayOf(e.date) > 0 && weekdayOf(e.date) < 5 &&
        /\b(spring|winter|christmas|easter|thanksgiving|april|february|mid-?\s?winter) (break|recess|vacation)\b/.test(t) && !/\b(ends?|last day)\b/.test(t) &&
        !calendar.some((x) => x !== e && sameReaders(e, x) && ((x.date <= plus(e.date, 1) && x.endDate >= plus(e.date, 1) && x.kind !== 'event') ||
          (x.date < e.date && dayGap(e.date, x.date) <= 14 && x.kind === 'break') || (x.date === plus(e.date, 1) && back(x))));
      if (!to && !begins && !lone && !LAST_BEFORE.test(t)) continue;

      let known = !!to;
      if (!to) {
        const next = calendar.filter((x) => x !== e && x.date > e.date && x.date <= plus(e.date, 24) && sameReaders(e, x))
          .map((x) => {
            const s = x.rawTitle.toLowerCase();
            if (back(x)) return plus(x.date, -1);
            if (/\b(break|recess|vacation)\b.{0,12}\b(ends?|last day)\b|\blast day of (\w+ ){0,2}(break|recess|vacation)\b/.test(s)) return x.date;
            // "Spring Break" on the Monday, and again on the Friday.
            if (lone && x.kind === 'break' && dayGap(x.date, e.date) <= 14) return sameName(x) ? x.date : plus(x.date, -1);
            return '';
          }).filter(Boolean).sort()[0];
        if (next) { to = next; known = true; }
        else if (/\b(winter|christmas|holiday|december|year)\b/.test(t)) {
          const y = +e.date.slice(0, 4);
          // Most are back on the first Monday, and some not before the 5th.
          to = e.date.slice(5, 7) === '12' ? iso({ y: y + 1, m: 1, d: 5 }) : plus(e.date, 7);
        } else {
          to = plus(e.date, 1);
          while (weekdayOf(to) !== 5) to = plus(to, 1);
        }
        if (lone && !known && e.date.slice(5, 7) !== '12') { to = e.date; while (weekdayOf(to) !== 5) to = plus(to, 1); }
      }
      if (!after && known) { e.endDate = to; continue; }
      const start = plus(e.date, 1);
      if (to < start) continue;
      added.push(Object.assign({}, e, { date: start, endDate: to, kind: known ? 'break' : 'check', fixed: true, guess: !known || undefined }));
    }
    // "Winter Recess" to the 1st and "Students Return" on the 5th: the 4th
    // is not a school day that anybody has announced.
    for (const x of calendar.slice()) {
      if (!back(x) || !/\b(students?|classes|school)\b/i.test(x.rawTitle)) continue;
      const before = calendar.concat(added).filter((e) => e !== x && sameReaders(e, x) && OFF_KINDS.indexOf(e.kind) >= 0 && e.endDate < x.date && dayGap(x.date, e.endDate) <= 10).map((e) => e.endDate).sort().pop();
      if (!before || !calendar.concat(added).some((e) => sameReaders(e, x) && e.kind === 'break' && e.endDate <= before && dayGap(before, e.endDate) <= 7)) continue;
      for (let d = plus(before, 1); d < x.date; d = plus(d, 1)) {
        if (weekdayOf(d) % 6) added.push(Object.assign({}, x, { date: d, endDate: d, kind: 'check', fixed: true }));
      }
    }
    for (const x of added) calendar.push(x);
  }

  /** "Classes Resume", "Students Return". Not the teachers, or the library books. */
  function back(x) {
    const s = x.rawTitle.toLowerCase();
    if (!/\bstudents?\b/.test(s) && /\b(teachers?|staff|faculty|employees?|chromebooks?|uniforms?|devices?|books?|librar\w*|laptops?|games?|forms?|slips?|band|sports?|ball|\w+ball|equipment|permission|photos?|pictures?|activit\w*|practices?|clubs?|athletics?|busing)\b/.test(s)) return false;
    return /\b(resum\w*|return\w*|re-?open\w*|back to school|back from|(first|1st) day back)\b|\b(school|classes) (begins?|starts?|in session)\b/.test(s);
  }

  /**
   * The days when hardly any school in the country is open. A calendar that
   * lists other days off and says nothing of Christmas has not been filled in
   * yet, or says it in words this app did not follow. Either way it is no
   * reason to answer "open".
   */
  function addGreatHolidays(calendar, schools, today) {
    if (!calendar.some((e) => OFF_KINDS.indexOf(e.kind) >= 0)) return;
    const nth = (y, m, wd, n) => {
      if (n < 0) { let d = iso({ y: y, m: m, d: 31 }); while (weekdayOf(d) !== wd) d = plus(d, -1); return d; }
      let d = iso({ y: y, m: m, d: 1 }); while (weekdayOf(d) !== wd) d = plus(d, 1); return plus(d, (n - 1) * 7);
    };
    const last = calendar[calendar.length - 1].date, days = [];
    for (let y = +today.slice(0, 4) - 1; y < +today.slice(0, 4) + 2; y++) {
      const t = nth(y, 11, 4, 4);
      days.push([nth(y, 9, 1, 1), 'Labor Day'], [t, 'Thanksgiving Day'], [plus(t, 1), 'the day after Thanksgiving'], [nth(y, 5, 1, -1), 'Memorial Day']);
      for (let d = y + '-12-24'; d <= (y + 1) + '-01-01'; d = plus(d, 1)) {
        days.push([d, d.slice(8) === '25' ? 'Christmas Day' : d.slice(8) === '01' ? "New Year's Day" : d.slice(8) === '24' ? 'Christmas Eve' : 'the week between Christmas and New Year']);
      }
    }
    for (const [d, name] of days) {
      if (d < today || d > last || weekdayOf(d) === 0 || weekdayOf(d) === 6) continue;
      const on = calendar.filter((e) => e.kind !== 'event' && e.date <= d && e.endDate >= d);
      if (on.some((e) => e.scope === 'district')) continue;
      const silent = schools.map((s) => s.id).filter((id) => !on.some((e) => e.schoolIds.indexOf(id) >= 0));
      if (schools.length && !silent.length) continue;
      const all = silent.length === schools.length;
      calendar.push({ date: d, endDate: d, title: name, rawTitle: name, kind: 'check', scope: all ? 'district' : 'school', schoolIds: all ? [] : silent,
                      allDay: true, startTime: null, url: '', fixed: true, unlisted: true });
    }
  }

  /**
   * The information file, from the schools and the calendars that were read.
   * Nothing here goes to the network. A feed with no text is one that could
   * not be read.
   */
  function assemble(info, rules, schools, feeds, now) {
    const orgId = info.orgId;
    let timeZone = info.timeZone || '';
    const parsed = [];
    for (const f of feeds) {
      if (!f.text) continue;
      if (!timeZone) timeZone = icsTimeZone(f.text);
    }
    if (!timeZone) timeZone = nearbyZone();
    const names = schoolNames(schools, info);
    for (const f of feeds) {
      if (!f.text) continue;
      const districtWide = isDistrictSection(f.section.name, info);
      for (const ev of parseIcs(f.text, timeZone)) {
        let kind = eventKind(rules, ev.summary);
        // "Thanksgiving Break (Early Release Nov 25)", the 25th to the 27th.
        if (kind === 'early_dismissal' && ev.endDate > ev.date && /\b(break|recess|vacation|holidays?)\b/i.test(ev.summary)) kind = 'check';
        const counts = SCHEDULE_KINDS.indexOf(kind) >= 0;
        // A day off on a calendar that is no school's own, the staff's or all
        // the elementary schools', is somebody's.
        const other = counts && !districtWide && (isGroup(f.section.name) || (isNotSchool(f.section.name) && OFF_KINDS.indexOf(kind) >= 0));
        if (other) { parsed.push({ ev: ev, districtWide: true, section: f.section, kind: 'check', fixed: true }); continue; }
        const some = counts && forSome(ev.summary, districtWide, names);
        // "No School - Elementary", on everybody's calendar. The app cannot
        // tell whose child is reading, so it says what is listed.
        parsed.push({ ev: ev, districtWide: districtWide, section: f.section, kind: some ? 'check' : kind, fixed: some });
      }
    }

    // Some districts publish no days off for the district as a whole - every
    // date is under each school. An entry that every one of its schools lists
    // is the district's, and is kept once. An entry that only some list is
    // theirs: two schools closed for a joint training day say nothing about a
    // third. The engine is told which sort of district this is, because here a
    // school that is silent about a day has not said that it is open.
    const perSchool = !parsed.some((p) => p.districtWide && OFF_KINDS.indexOf(p.kind) >= 0);
    const keyOf = (ev) => ev.date + '|' + ev.endDate + '|' + ev.summary.toLowerCase();
    const listedBy = new Map();
    for (const p of parsed) {
      if (p.districtWide) continue;
      const key = keyOf(p.ev);
      if (!listedBy.has(key)) listedBy.set(key, new Set());
      listedBy.get(key).add(slug(p.section.name));
    }
    const everySchool = (key) => perSchool && schools.length > 1 && listedBy.has(key) &&
      schools.every((s) => listedBy.get(key).has(s.id));

    const calendar = [];
    const seen = new Set(), rows = new Map();
    for (const p of parsed) {
      const ev = p.ev;
      const key = keyOf(ev);
      const isDistrict = p.districtWide || everySchool(key);

      // Schools republish the district's dates, so the same day arrives
      // several times. The district's copy wins, exactly as it does for a
      // stored district, and a date promoted to districtwide is only kept
      // once however many schools listed it. A date that several schools
      // list is one entry with their names on it.
      if (seen.has(key)) continue;
      const id = slug(p.section.name);
      if (isDistrict) seen.add(key);
      else if (rows.has(key)) {
        const ids = rows.get(key).schoolIds;
        if (ids.indexOf(id) < 0) ids.push(id);
        continue;
      }

      const row = {
        date: ev.date,
        endDate: ev.endDate,
        title: cleanTitle(rules, ev.summary),
        rawTitle: ev.summary,
        kind: p.kind,
        scope: isDistrict ? 'district' : 'school',
        schoolIds: isDistrict ? [] : [id],
        allDay: ev.allDay,
        startTime: null,
        url: ''
      };
      if (p.fixed) row.fixed = true;                 // not to be read from the title again
      if (!isDistrict) rows.set(key, row);
      calendar.push(row);
    }
    spanBreaks(calendar);
    calendar.sort((a, b) => a.date.localeCompare(b.date));
    const today = iso({ y: now.getFullYear(), m: now.getMonth() + 1, d: now.getDate() });
    // A feed that begins with what is still to come says nothing of a break
    // that is under way. Read for the first time, it cannot speak for the
    // rest of this week.
    const firstListed = calendar.length ? calendar[0].date : '';
    let since = '';
    if (firstListed > today) {
      since = plus(today, 1);
      while (weekdayOf(since) !== 1) since = plus(since, 1);
      if (firstListed < since) since = firstListed;
    }
    // Nor is a ball game listed for today a reason to call the rest of
    // spring break open. At the time of year for one, with nothing past in
    // the feed and no such break still to come, this week is not known.
    const md = today.slice(5), season = md >= '03-08' && md <= '04-30' ? /\b(spring|easter|april|march)\b/ : md >= '12-18' || md <= '01-06' ? /\b(winter|christmas|holidays?|new year)/ : null;
    if (season && calendar.length && !calendar.some((e) => e.date < today && !e.unlisted) &&
        !calendar.some((e) => (OFF_KINDS.indexOf(e.kind) >= 0 || e.kind === 'check') && e.endDate <= plus(today, 60) && season.test(e.rawTitle.toLowerCase()))) {
      since = plus(today, 1);
      while (weekdayOf(since) !== 1) since = plus(since, 1);
    }
    addGreatHolidays(calendar, schools, today);
    calendar.sort((a, b) => a.date.localeCompare(b.date));

    // Some entries repeat weekly with no end, so the feed hands back every
    // occurrence to the year 2099: nine and a half thousand entries for a
    // district with about three hundred real dates. Nothing past the end of
    // this school year is any use to a parent, and keeping it would fill the
    // phone's storage with picture days in 2074.
    // From June, when next year's calendar goes up, next year counts too.
    const endYear = now.getMonth() >= 5 ? now.getFullYear() + 1 : now.getFullYear();
    const horizon = endYear + '-08-31';
    const trimmed = calendar.filter((c) => c.date <= horizon);

    const site = String(info.url || '').replace(/\/+$/, '');
    return {
      schemaVersion: 1,
      generatedAt: now.toISOString().replace(/\.\d+Z$/, 'Z'),
      builtInApp: true,
      reader: READER,
      since: since,
      perSchool: perSchool,
      // Schools whose own calendar could not be read this time.
      unread: schools.filter((s) => feeds.some((f) => !f.text && f.section.id === s.sectionId)).map((s) => s.id),
      district: {
        name: info.name || 'Your district',
        shortName: info.shortName || '',
        url: site,
        orgId: orgId,
        phone: '',
        address: '',
        timeZone: timeZone,
        pages: site ? { calendar: site + '/events/', events: site + '/events/',
                        hours: site, feed: site + '/live-feed/' }
                    : { calendar: '', events: '', hours: '', feed: '' }
      },
      schools: schools,
      bells: [],
      calendar: trimmed,
      facts: [],
      contacts: [],
      alertFeedUrl: API + '/' + orgId + '/cms/live_feeds',
      schoolFeedUrls: {},
      alerts: []
    };
  }

  /** How many weekdays there are from one day to another, both counted. */
  function schoolDays(from, to) {
    let n = 0;
    for (let d = from; d <= (to || from); d = plus(d, 1)) if (weekdayOf(d) % 6) n++;
    return n;
  }

  /** The days of an old entry that a new list says nothing about: none, all of it, or what is left at one end of a break. */
  function missingFrom(e, listed, today, opens, before) {
    const end = e.endDate || e.date, title = String(e.rawTitle || e.title || '').toLowerCase();
    const words = title.split(/[^a-z]+/).filter((w) => w.length > 3 && !/^(school|schools|district|closed|students?|staff|days?)$/.test(w));
    const on = listed.filter((x) => x.date <= end && (x.endDate || x.date) >= e.date && (SCHEDULE_KINDS.indexOf(x.kind) >= 0 || x.kind === 'check' || opens(x) ||
      words.some((w) => String(x.rawTitle || x.title || '').toLowerCase().indexOf(w) >= 0)));
    const moved = !e.gone && listed.some((x) => String(x.rawTitle || x.title || '').toLowerCase() === title && Math.abs(dayGap(x.date, e.date)) <= 10 && x.date !== e.date &&
      // It was there already: the Monday of a break entered day by day.
      !before.some((y) => y.date === x.date && String(y.rawTitle || y.title || '').toLowerCase() === title) &&
      schoolDays(x.date, x.endDate) >= schoolDays(e.date, end));
    if (moved) return [];
    const out = [];
    let run = null;
    for (let d = e.date < today ? today : e.date; d <= end; d = plus(d, 1)) {
      const open = weekdayOf(d) % 6 !== 0 && !on.some((x) => x.date <= d && (x.endDate || x.date) >= d);
      if (!open) { if (weekdayOf(d) % 6) run = null; continue; }
      if (run) run.endDate = d;
      else { run = Object.assign({}, e, { date: d, endDate: d }); out.push(run); }
    }
    // What is left of a break, at either end.
    if (on.length && schoolDays(e.date, end) > 2) for (const part of out) part.rest = true;
    return out;
  }

  const dayGap = (a, b) => Math.round((new Date(a + 'T12:00:00Z') - new Date(b + 'T12:00:00Z')) / 864e5);

  /** Still believed for three days of asking again, and after that "check", never "open". */
  function gone(e, today) {
    const since = e.gone || today;
    const late = dayGap(today, since) >= 3;
    // A verdict, and not to be read from the title again.
    return Object.assign({}, e, { gone: since, was: e.was || e.kind, kind: late ? 'check' : e.kind, fixed: late || e.fixed });
  }

  /**
   * A fresh copy, with what the one before it knew and this one could not
   * know. The feed drops a day once it has passed, and one school's calendar
   * may not have answered. Neither is the district taking a day off back.
   * Whatever was read this time stands as it was read.
   *
   * @param today  yyyy-mm-dd
   * @param rules  window.RULES, to read an older version's copy again
   */
  function renew(old, fresh, today, rules) {
    if (!old || !old.builtInApp) return fresh;
    const isOff = (e) => e.scope === 'district' && OFF_KINDS.indexOf(e.kind) >= 0;
    const sameReader = old.reader === fresh.reader;
    // What the last copy could speak for, this one can too.
    fresh.since = old.since || '';
    // "School in Session", on a day that was off: the district has spoken.
    const says = rules && rules.openDay ? new RegExp(rules.openDay, 'i') : null;
    const opens = (x) => !!says && says.test(String(x.rawTitle || x.title || ''));
    if (!sameReader) {
      old = Object.assign({}, old, { calendar: (old.calendar || []).map((e) => (e.fixed ? e
        : Object.assign({}, e, { kind: eventKind(rules, e.rawTitle || e.title) }))) });
    }
    // "Spring Break", on the Monday alone: the rest of the week was worked out
    // from the title, and what the last copy was told about it is better.
    if (sameReader) {
      fresh.calendar = fresh.calendar.filter((g) => !g.guess || !(old.calendar || []).some((e) => !e.guess && OFF_KINDS.indexOf(e.kind) >= 0 && sameReaders(e, g) &&
        e.date <= g.date && (e.endDate || e.date) >= g.date));
    }
    // Whether this feed still lists a day once it is here, or is over. If it
    // does, one that is gone was taken back.
    const listsToday = fresh.calendar.some((e) => e.date <= today && !e.unlisted), listsPast = fresh.calendar.some((e) => e.date < today && !e.unlisted);
    let kept = false;
    // Days that were listed, and are not any more. One that is gone was taken
    // back, and one with the same name a few days off was moved. When it is
    // several at once, a whole break or the most of one, or nothing is left at
    // all, that is a calendar being worked on or half read, not spring break
    // called off.
    const missing = (before, listed) => {
      const alive = listed.some((e) => SCHEDULE_KINDS.indexOf(e.kind) >= 0), lost = [];
      for (const e of before) {
        if (e.unlisted || (e.endDate || e.date) < today || (HELD_KINDS.indexOf(e.kind) < 0 && !e.gone)) continue;
        // Under way, in a feed that lists only what is coming: see below.
        if (e.date <= today && !(e.date === today ? listsToday : listsPast)) continue;
        for (const part of missingFrom(e, listed, today, opens, before)) lost.push(part);
      }
      const off = lost.filter((e) => OFF_KINDS.indexOf(e.was || e.kind) >= 0), days = (e) => schoolDays(e.date, e.endDate);
      return off.length > 1 || lost.length > 2 || (lost.length && !alive) || off.some((e) => days(e) > 2 || e.rest) || lost.some((e) => e.gone) ? lost : [];
    };
    if (sameReader && !old.perSchool) {
      const isAll = (e) => e.scope === 'district';
      for (const e of missing((old.calendar || []).filter(isAll), fresh.calendar.filter(isAll))) { fresh.calendar.push(gone(e, today)); kept = true; }
    }
    // The same for each school's own list.
    if (sameReader) {
      const held = new Map();
      for (const s of (fresh.schools || [])) {
        const reads = (e) => (e.scope === 'district' ? !!old.perSchool : (e.schoolIds || []).indexOf(s.id) >= 0);
        const own = fresh.calendar.filter((e) => e.scope !== 'district' && (e.schoolIds || []).indexOf(s.id) >= 0);
        if ((fresh.unread || []).indexOf(s.id) >= 0 || !(own.length || (old.perSchool && fresh.calendar.length)) || !(old.schools || []).some((x) => x.id === s.id)) continue;
        for (const e of missing((old.calendar || []).filter(reads), fresh.calendar.filter((x) => x.scope === 'district' || (x.schoolIds || []).indexOf(s.id) >= 0))) {
          const key = `${e.date}|${e.endDate || e.date}|${e.kind}|${e.rawTitle || e.title}`;
          if (!held.has(key)) held.set(key, Object.assign(gone(e, today), { scope: 'school', schoolIds: [] }));
          held.get(key).schoolIds.push(s.id);
        }
      }
      for (const e of held.values()) { fresh.calendar.push(e); kept = true; }
    }
    // One school's calendar that came back with nothing in it.
    if (sameReader) {
      for (const s of (fresh.schools || [])) {
        const his = (e) => e.scope !== 'district' && (e.schoolIds || []).indexOf(s.id) >= 0;
        if ((fresh.unread || []).indexOf(s.id) >= 0 || fresh.calendar.some(his)) continue;
        const own = (old.calendar || []).filter((e) => his(e) && e.date > today && HELD_KINDS.indexOf(e.kind) >= 0 && !fresh.calendar.some((x) => x.scope === 'district' && x.date === e.date));
        for (const e of own) fresh.calendar.push(Object.assign(gone(e, today), { schoolIds: [s.id] }));
        if (own.length) kept = true;
      }
    }
    const unread = fresh.unread || [], unreadBefore = old.unread || [];
    const everyone = (fresh.schools || []).map((s) => s.id), before = (old.schools || []).map((s) => s.id);
    // Who each entry was read for this time: a set of schools, or '*'.
    const have = new Map();
    const keyOf = (e) => e.date + '|' + String(e.rawTitle || '').toLowerCase();
    for (const e of fresh.calendar) {
      const at = have.get(keyOf(e)) || new Set();
      for (const id of (e.scope === 'district' ? ['*'] : (e.schoolIds || []))) at.add(id);
      have.set(keyOf(e), at);
    }
    for (const e of (old.calendar || [])) {
      const at = have.get(keyOf(e)) || new Set();
      if (at.has('*')) continue;
      // Over, or under way: a winter break that began last week is dropped by
      // a feed that lists what is coming, and is still on.
      const over = (e.endDate || e.date) < today;
      const past = e.date <= today && !e.unlisted && HELD_KINDS.indexOf(e.kind) >= 0 &&
        (over || !(e.date === today ? listsToday : listsPast));
      const everywhere = e.scope === 'district';
      if (everywhere && past && !at.size) { fresh.calendar.push(e); continue; }
      // Where the days off are published school by school, one that is the
      // district's is so because every school listed it, this one included.
      const whose = everywhere ? (fresh.perSchool ? everyone.filter((id) => before.indexOf(id) >= 0) : []) : (e.schoolIds || []);
      const ids = whose.filter((id) => !at.has(id) && (past || (sameReader && unread.indexOf(id) >= 0)));
      if (ids.length) fresh.calendar.push(Object.assign({}, e, { scope: 'school', schoolIds: ids }));
    }
    fresh.calendar.sort((a, b) => a.date.localeCompare(b.date));
    // Known from last time, so it can be answered from.
    fresh.unread = unread.filter((id) => !sameReader || unreadBefore.indexOf(id) >= 0 || before.indexOf(id) < 0);
    fresh.retry = unread.length > 0 || kept;
    // A district that publishes its days off for everybody still does, once
    // the last of them is behind it.
    if (fresh.calendar.some(isOff) && !old.perSchool) fresh.perSchool = false;
    return fresh;
  }

  // ================================================== whose district is it

  // Most of the list has no state, and there are Lincoln Counties in more
  // than twenty of them. A district's own posts usually settle it: a k12
  // address, a town with its zip code, the state's name. This says what the
  // posts point to, and says nothing when they don't.

  const STATES = 'AL Alabama 6|AK Alaska 9|AZ Arizona 7|AR Arkansas 6|CA California 8|CO Colorado 7|CT Connecticut 5|DE Delaware 5|FL Florida 56|GA Georgia 5|HI Hawaii 10|ID Idaho 78|IL Illinois 6|IN Indiana 56|IA Iowa 6|KS Kansas 67|KY Kentucky 56|LA Louisiana 6|ME Maine 5|MD Maryland 5|MA Massachusetts 5|MI Michigan 56|MN Minnesota 6|MS Mississippi 6|MO Missouri 6|MT Montana 7|NE Nebraska 67|NV Nevada 87|NH New Hampshire 5|NJ New Jersey 5|NM New Mexico 7|NY New York 5|NC North Carolina 5|ND North Dakota 67|OH Ohio 5|OK Oklahoma 6|OR Oregon 87|PA Pennsylvania 5|RI Rhode Island 5|SC South Carolina 5|SD South Dakota 67|TN Tennessee 56|TX Texas 67|UT Utah 7|VT Vermont 5|VA Virginia 5|WA Washington State 8|WV West Virginia 5|WI Wisconsin 6|WY Wyoming 7'
    .split('|').map((x) => { const m = /^(..) (.+) (\d+)$/.exec(x); return { code: m[1], name: m[2], hours: m[3] === '10' ? [10] : m[3].split('').map(Number) }; });
  const ZONES = { 5: 'Eastern', 6: 'Central', 7: 'Mountain', 8: 'Pacific', 9: 'Alaska', 10: 'Hawaii' };

  /** The clock a post was written by, from "...T11:16:28-08:00". Only in the months when nobody's clock is an hour ahead: in July, -07:00 is California and Arizona both. */
  function zoneHours(posts) {
    for (const p of posts) {
      const m = /^\d{4}-(\d\d)-(\d\d)T.*-(\d\d):00$/.exec(String((p && p.time) || ''));
      if (!m) continue;
      const md = m[1] + m[2];
      if ((md >= '1108' || md <= '0307') && ZONES[Number(m[3])]) return Number(m[3]);
    }
    return 0;
  }

  /** The states one post points to: 2 for a k12 address or a zip code, 1 for "Stanford, KY" or a name. */
  function statesIn(text) {
    const votes = {};
    const add = (code, n) => { votes[code] = Math.max(votes[code] || 0, n); };
    const known = (code) => STATES.some((s) => s.code === code);
    let m;
    const k12 = /\bk12\.([a-z]{2})\.us\b/gi, zip = /,\s*([A-Z]{2})\.?,?\s+\d{5}\b/g, town = /[a-z](?:,| -)\s([A-Z]{2})(?![A-Za-z'’])/g;
    while ((m = k12.exec(text))) if (known(m[1].toUpperCase())) add(m[1].toUpperCase(), 2);
    while ((m = zip.exec(text))) if (known(m[1])) add(m[1], 2);
    while ((m = town.exec(text))) if (known(m[1])) add(m[1], 1);
    // Not Kansas City, which is mostly in Missouri, nor the Virginia in West Virginia.
    const t = text.replace(/\bKansas City\b/gi, ' ');
    for (const s of STATES) {
      if (new RegExp('\\b' + s.name + '\\b').test(s.code === 'VA' ? t.replace(/West Virginia/g, ' ') : t)) add(s.code, 1);
    }
    return votes;
  }

  /**
   * What a district's own posts say about where it is: {state, code, zone,
   * post, on}, each empty when they don't say.
   */
  function whereabouts(posts) {
    const list = (posts || []).filter((p) => p && typeof p === 'object');
    const total = {};
    for (const p of list) {
      const votes = statesIn([p.status, p.facebook_page].filter(Boolean).join(' \n '));
      for (const c of Object.keys(votes)) total[c] = (total[c] || 0) + votes[c];
    }
    const hours = zoneHours(list);
    const order = STATES.filter((s) => total[s.code]).sort((a, b) => total[b.code] - total[a.code]);
    const top = order[0], next = order[1] ? total[order[1].code] : 0;
    // Two posts at least, twice as much as for any other state, and the
    // right clock. A band trip to Florida is not a district in Florida.
    const sure = top && total[top.code] >= 3 && total[top.code] >= 2 * next && (!hours || top.hours.indexOf(hours) >= 0);
    const newest = list.find((p) => String(p.status || '').trim());
    const said = newest ? String(newest.status).replace(/<[^>]*>/g, ' ').replace(/\s+/g, ' ').trim() : '';
    return {
      state: sure ? top.name.replace(' State', '') : '', code: sure ? top.code : '',
      zone: hours ? ZONES[hours] : '',
      post: said.length > 140 ? said.slice(0, 140).replace(/\s+\S*$/, '') + '…' : said,
      on: newest ? String(newest.time || newest.formatted_date || '').slice(0, 10) : ''
    };
  }

  /** The same, read now. Null when the posts can't be read. */
  async function fetchWhereabouts(orgId) {
    try {
      const j = await getJson(API + '/' + orgId + '/cms/live_feeds');
      return j && Array.isArray(j.live_feeds) ? whereabouts(j.live_feeds) : null;
    } catch (e) { return null; }
  }

  global.DistrictData = {
    build: build,
    assemble: assemble,
    renew: renew,
    isWhole: isWhole,
    READER: READER,
    fetchSections: fetchSections,
    whereabouts: whereabouts,
    fetchWhereabouts: fetchWhereabouts,
    parseIcs: parseIcs,
    icsTimeZone: icsTimeZone,
    eventKind: eventKind,
    cleanTitle: cleanTitle,
    guessLevel: guessLevel,
    cleanSectionName: cleanSectionName,
    isDistrictSection: isDistrictSection,
    isNotSchool: isNotSchool,
    isGroup: isGroup,
    slug: slug,
    API: API
  };
})(window);
