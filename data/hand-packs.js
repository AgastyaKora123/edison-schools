// Copied from tools/content/hand-packs.json - edit that file, not this one.
window.HAND_PACKS = {
 "_comment": "Districts typed in by hand, because nothing on their websites can be read by a program. Every date and phone number was read on the page named beside it. Edit this file, then run nothing: the monthly refresh copies it into the app, and tools/ios has its own copy in Resources/hand-packs.json. The checks are tools/web/magnet-check.js.",
 "packs": [
  {
   "schemaVersion": 2,
   "handMade": true,
   "generatedAt": "2026-12-30T17:00:00Z",
   "checkedOn": "2026-12-30",
   "district": {
    "name": "Middlesex County Magnet Schools",
    "shortName": "Middlesex Magnet",
    "state": "NJ",
    "url": "https://www.mcmsnj.net",
    "orgId": 900000001,
    "phone": "732-257-3300",
    "address": "112 Rues Lane, East Brunswick, NJ 08816",
    "timeZone": "America/New_York",
    "pages": {
     "calendar": "https://www.mcmsnj.net/district-calendar",
     "events": "https://www.mcmsnj.net/district-calendar",
     "hours": "https://www.mcmsnj.net/schools",
     "feed": "https://www.mcmsnj.net/"
    },
    "levelLabels": {
     "high": "High schools (9-12)"
    }
   },
   "closings": {
    "seen": false,
    "where": "mcmsnj.net",
    "url": "https://www.mcmsnj.net/",
    "how": "posted on the district website, and the district sends an automated call"
   },
   "names": [
    "middlesex county magnet",
    "middlesex magnet",
    "mcmsnj"
   ],
   "nearNames": [
    "edison academy",
    "edison magnet",
    "woodbridge academy",
    "woodbridge magnet",
    "east brunswick magnet",
    "perth amboy magnet",
    "piscataway magnet",
    "innovation magnet",
    "mcms",
    "eams",
    "wams",
    "ebms",
    "magnet school",
    "magnet schools",
    "the magnet",
    "the magnets",
    "vo tech",
    "votech",
    "county magnet",
    "county vocational"
   ],
   "near": [
    20425,
    3696,
    3615,
    5183,
    32296,
    10992,
    5079,
    33878,
    13735
   ],
   "neighbours": [
    {
     "orgId": 20425,
     "say": [
      "edison township",
      "edison public schools",
      "edison district",
      "edison schools",
      "edison school district",
      "edison high",
      "jps",
      "jp stevens",
      "j p stevens",
      "john p stevens",
      "j.p. stevens"
     ]
    }
   ],
   "schools": [
    {
     "id": "mcms-ea",
     "name": "Edison Academy Magnet School",
     "shortName": "Edison Academy",
     "level": "high",
     "aliases": [
      "edison academy",
      "edison academy magnet",
      "eams",
      "edison magnet",
      "edison campus",
      "edison"
     ],
     "url": "https://eams.mcmsnj.net"
    },
    {
     "id": "mcms-wa",
     "name": "Woodbridge Academy Magnet School",
     "shortName": "Woodbridge Academy",
     "level": "high",
     "aliases": [
      "woodbridge academy",
      "woodbridge academy magnet",
      "wams",
      "woodbridge magnet",
      "woodbridge"
     ],
     "url": "https://wams.mcmsnj.net"
    },
    {
     "id": "mcms-eb",
     "name": "East Brunswick Magnet School",
     "shortName": "East Brunswick",
     "level": "high",
     "aliases": [
      "east brunswick magnet",
      "east brunswick campus",
      "ebms",
      "east brunswick"
     ],
     "url": "https://ebms.mcmsnj.net"
    },
    {
     "id": "mcms-pa",
     "name": "Perth Amboy Magnet School",
     "shortName": "Perth Amboy",
     "level": "high",
     "aliases": [
      "perth amboy magnet",
      "perth amboy campus",
      "pams",
      "perth amboy"
     ],
     "url": "https://pams.mcmsnj.net"
    },
    {
     "id": "mcms-pi",
     "name": "Piscataway Magnet School",
     "shortName": "Piscataway",
     "level": "high",
     "aliases": [
      "piscataway magnet",
      "piscataway campus",
      "piscataway"
     ],
     "url": "https://pms.mcmsnj.net"
    },
    {
     "id": "mcms-im",
     "name": "Innovation Magnet School",
     "shortName": "Innovation",
     "level": "high",
     "aliases": [
      "innovation magnet",
      "innovation"
     ],
     "url": "https://ims.mcmsnj.net"
    }
   ],
   "bells": [
    {
     "level": "high",
     "schoolId": "mcms-ea",
     "label": "",
     "regular": {
      "start": "08:45",
      "end": "15:30"
     },
     "delayed": {
      "start": "10:45",
      "end": "15:30"
     },
     "early": {
      "start": "08:45",
      "end": "13:30"
     },
     "url": "https://eams.mcmsnj.net/about-us/daily-schedule"
    },
    {
     "level": "high",
     "schoolId": "mcms-wa",
     "label": "",
     "regular": {
      "start": "08:50",
      "end": "15:30"
     },
     "delayed": {
      "start": "10:45",
      "end": "15:30"
     },
     "early": {
      "start": "08:47",
      "end": "13:30"
     },
     "url": "https://sites.google.com/mcmsnj.net/forstudents/home"
    },
    {
     "level": "high",
     "schoolId": "mcms-eb",
     "label": "",
     "regular": {
      "start": "08:50",
      "end": "15:30"
     },
     "delayed": {
      "start": "10:50",
      "end": "15:30"
     },
     "early": {
      "start": "08:50",
      "end": "13:30"
     },
     "url": "https://ebms.mcmsnj.net/about-us/daily-schedule",
     "arrive": {
      "delayed": "10:45"
     }
    },
    {
     "level": "high",
     "schoolId": "mcms-pa",
     "label": "",
     "regular": {
      "start": "08:50",
      "end": "15:30"
     },
     "delayed": {
      "start": "10:45",
      "end": "15:30"
     },
     "early": {
      "start": "08:50",
      "end": "13:30"
     },
     "url": "https://pams.mcmsnj.net/resources/student-resources",
     "note": "These are from the 2025-26 handbook, the newest one the school has posted."
    },
    {
     "level": "high",
     "schoolId": "mcms-pi",
     "label": "",
     "regular": {
      "start": "08:50",
      "end": "15:30"
     },
     "delayed": {
      "start": "10:50",
      "end": "15:30"
     },
     "early": {
      "start": "08:50",
      "end": "13:30"
     },
     "url": "https://docs.google.com/document/d/1g4w0zgLRW-M5HnXO2di48Jy6VTGgWpGLub38w6pMqTk/edit",
     "arrive": {
      "delayed": "10:45"
     }
    }
   ],
   "calendar": [
    {
     "date": "2026-09-01",
     "endDate": "2026-09-01",
     "title": "Staff Development",
     "rawTitle": "Staff Development",
     "kind": "event",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-09-02",
     "endDate": "2026-09-02",
     "title": "School Faculty Meetings",
     "rawTitle": "School Faculty Meetings",
     "kind": "event",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-09-03",
     "endDate": "2026-09-03",
     "title": "First Day of School",
     "rawTitle": "First Day of School",
     "kind": "first_day",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-09-07",
     "endDate": "2026-09-07",
     "title": "Labor Day",
     "rawTitle": "Labor Day",
     "kind": "closed",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-09-21",
     "endDate": "2026-09-21",
     "title": "Fall Recess",
     "rawTitle": "Fall Recess",
     "kind": "closed",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-09-23",
     "endDate": "2026-09-23",
     "title": "Parents' Night, schools close at 1:30 PM",
     "rawTitle": "Parents' Night, schools close at 1:30 PM",
     "kind": "early_dismissal",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "endTime": "13:30",
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-10-06",
     "endDate": "2026-10-06",
     "title": "Staff Development, schools close at 1:30 PM",
     "rawTitle": "Staff Development, schools close at 1:30 PM",
     "kind": "early_dismissal",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "endTime": "13:30",
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-11-02",
     "endDate": "2026-11-02",
     "title": "Columbus Day and Indigenous Peoples' Day (observed)",
     "rawTitle": "Columbus Day and Indigenous Peoples' Day (observed)",
     "kind": "closed",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-11-03",
     "endDate": "2026-11-03",
     "title": "Election Day",
     "rawTitle": "Election Day",
     "kind": "closed",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-11-04",
     "endDate": "2026-11-04",
     "title": "Veterans Day (observed)",
     "rawTitle": "Veterans Day (observed)",
     "kind": "closed",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-11-05",
     "endDate": "2026-11-06",
     "title": "NJEA Convention",
     "rawTitle": "NJEA Convention",
     "kind": "closed",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-11-19",
     "endDate": "2026-11-19",
     "title": "Open House, schools close at 1:30 PM",
     "rawTitle": "Open House, schools close at 1:30 PM",
     "kind": "early_dismissal",
     "scope": "schools",
     "schoolIds": [
      "mcms-eb",
      "mcms-pa",
      "mcms-pi",
      "mcms-im"
     ],
     "allDay": true,
     "startTime": null,
     "endTime": "13:30",
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-11-19",
     "endDate": "2026-11-19",
     "title": "Early dismissal at the other four schools",
     "rawTitle": "Early dismissal at the other four schools",
     "kind": "check",
     "scope": "schools",
     "schoolIds": [
      "mcms-ea",
      "mcms-wa"
     ],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true,
     "say": "There is school on Thursday, November 19, 2026. The calendar lists a 1:30 PM dismissal for East Brunswick, Innovation, Perth Amboy and Piscataway only, so check with the school about the time."
    },
    {
     "date": "2026-11-25",
     "endDate": "2026-11-25",
     "title": "Day before Thanksgiving, schools close at 1:30 PM",
     "rawTitle": "Day before Thanksgiving, schools close at 1:30 PM",
     "kind": "early_dismissal",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "endTime": "13:30",
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-11-26",
     "endDate": "2026-11-27",
     "title": "Thanksgiving Recess",
     "rawTitle": "Thanksgiving Recess",
     "kind": "break",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-12-08",
     "endDate": "2026-12-08",
     "title": "Staff Development, schools close at 1:30 PM",
     "rawTitle": "Staff Development, schools close at 1:30 PM",
     "kind": "early_dismissal",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "endTime": "13:30",
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-12-23",
     "endDate": "2026-12-23",
     "title": "Day before Winter Recess, schools close at 1:30 PM",
     "rawTitle": "Day before Winter Recess, schools close at 1:30 PM",
     "kind": "early_dismissal",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "endTime": "13:30",
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2026-12-24",
     "endDate": "2027-01-01",
     "title": "Winter Recess",
     "rawTitle": "Winter Recess",
     "kind": "break",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-01-04",
     "endDate": "2027-01-04",
     "title": "Schools Reopen",
     "rawTitle": "Schools Reopen",
     "kind": "event",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-01-12",
     "endDate": "2027-01-12",
     "title": "Staff Development, schools close at 1:30 PM",
     "rawTitle": "Staff Development, schools close at 1:30 PM",
     "kind": "early_dismissal",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "endTime": "13:30",
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-01-18",
     "endDate": "2027-01-18",
     "title": "Martin Luther King Jr. Day",
     "rawTitle": "Martin Luther King Jr. Day",
     "kind": "closed",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-02-09",
     "endDate": "2027-02-09",
     "title": "Staff Development, schools close at 1:30 PM",
     "rawTitle": "Staff Development, schools close at 1:30 PM",
     "kind": "early_dismissal",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "endTime": "13:30",
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-02-15",
     "endDate": "2027-02-15",
     "title": "Presidents' Day Recess",
     "rawTitle": "Presidents' Day Recess",
     "kind": "closed",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-03-26",
     "endDate": "2027-04-02",
     "title": "Spring Recess",
     "rawTitle": "Spring Recess",
     "kind": "break",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-04-05",
     "endDate": "2027-04-05",
     "title": "Schools Reopen",
     "rawTitle": "Schools Reopen",
     "kind": "event",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-04-14",
     "endDate": "2027-04-14",
     "title": "Parent Information Session, schools close at 1:30 PM",
     "rawTitle": "Parent Information Session, schools close at 1:30 PM",
     "kind": "early_dismissal",
     "scope": "schools",
     "schoolIds": [
      "mcms-ea",
      "mcms-wa"
     ],
     "allDay": true,
     "startTime": null,
     "endTime": "13:30",
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-04-14",
     "endDate": "2027-04-14",
     "title": "Early dismissal at Edison Academy and Woodbridge Academy",
     "rawTitle": "Early dismissal at Edison Academy and Woodbridge Academy",
     "kind": "check",
     "scope": "schools",
     "schoolIds": [
      "mcms-eb",
      "mcms-pa",
      "mcms-pi",
      "mcms-im"
     ],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true,
     "say": "There is school on Wednesday, April 14, 2027. The calendar lists a 1:30 PM dismissal for Edison Academy and Woodbridge Academy only, so check with the school about the time."
    },
    {
     "date": "2027-04-29",
     "endDate": "2027-04-29",
     "title": "Advisory Dinner",
     "rawTitle": "Advisory Dinner",
     "kind": "event",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-04-30",
     "endDate": "2027-04-30",
     "title": "Staff Development, schools close at 1:30 PM",
     "rawTitle": "Staff Development, schools close at 1:30 PM",
     "kind": "early_dismissal",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "endTime": "13:30",
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-05-31",
     "endDate": "2027-05-31",
     "title": "Memorial Day",
     "rawTitle": "Memorial Day",
     "kind": "closed",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-06-17",
     "endDate": "2027-06-17",
     "title": "Early Dismissal",
     "rawTitle": "Early Dismissal",
     "kind": "early_dismissal",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-06-18",
     "endDate": "2027-06-18",
     "title": "Juneteenth (observed)",
     "rawTitle": "Juneteenth (observed)",
     "kind": "closed",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-06-21",
     "endDate": "2027-06-21",
     "title": "Early Dismissal",
     "rawTitle": "Early Dismissal",
     "kind": "early_dismissal",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-06-22",
     "endDate": "2027-06-22",
     "title": "Last Day of School and Graduation, 1:30 PM dismissal",
     "rawTitle": "Last Day of School and Graduation, 1:30 PM dismissal",
     "kind": "early_dismissal",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "endTime": "13:30",
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    },
    {
     "date": "2027-06-22",
     "endDate": "2027-06-22",
     "title": "Last Day of School",
     "rawTitle": "Last Day of School",
     "kind": "last_day",
     "scope": "district",
     "schoolIds": [],
     "allDay": true,
     "startTime": null,
     "url": "https://www.mcmsnj.net/district-calendar",
     "printed": true,
     "fixed": true
    }
   ],
   "contacts": [
    {
     "schoolId": "mcms-ea",
     "phone": "732-452-2600",
     "fax": "",
     "address": "100 Technology Drive, Edison, NJ 08837",
     "phones": [
      "732-452-2600"
     ],
     "emails": [
      "ea-attendance@mcmsnj.net"
     ],
     "url": "https://eams.mcmsnj.net",
     "readAt": "https://eams.mcmsnj.net",
     "read": "2026-12-30"
    },
    {
     "schoolId": "mcms-wa",
     "phone": "732-634-5858",
     "fax": "",
     "address": "1 Convery Boulevard, Woodbridge, NJ 07095",
     "phones": [
      "732-634-5858"
     ],
     "emails": [],
     "url": "https://wams.mcmsnj.net",
     "readAt": "https://wams.mcmsnj.net",
     "read": "2026-12-30"
    },
    {
     "schoolId": "mcms-eb",
     "phone": "732-254-8700",
     "fax": "",
     "address": "112 Rues Lane, East Brunswick, NJ 08816",
     "phones": [
      "732-254-8700"
     ],
     "emails": [
      "ebattend@mcmsnj.net"
     ],
     "url": "https://ebms.mcmsnj.net",
     "readAt": "https://ebms.mcmsnj.net",
     "read": "2026-12-30"
    },
    {
     "schoolId": "mcms-pa",
     "phone": "732-376-6300",
     "fax": "",
     "address": "457 High Street, Perth Amboy, NJ 08861",
     "phones": [
      "732-376-6300"
     ],
     "emails": [],
     "url": "https://pams.mcmsnj.net",
     "readAt": "https://pams.mcmsnj.net",
     "read": "2026-12-30"
    },
    {
     "schoolId": "mcms-pi",
     "phone": "732-985-0717",
     "fax": "",
     "address": "21 Suttons Lane, Piscataway, NJ 08854",
     "phones": [
      "732-985-0717"
     ],
     "emails": [],
     "url": "https://pms.mcmsnj.net",
     "readAt": "https://pms.mcmsnj.net",
     "read": "2026-12-30"
    },
    {
     "schoolId": "mcms-im",
     "phone": "732-452-2601",
     "fax": "",
     "address": "1 Innovation Way, Edison, NJ 08837",
     "phones": [
      "732-452-2601"
     ],
     "emails": [],
     "url": "https://ims.mcmsnj.net",
     "readAt": "https://ims.mcmsnj.net",
     "read": "2026-12-30"
    }
   ],
   "parentAnswers": {
    "districtId": 900000001,
    "otherwise": [
     "Schoolo doesn't have that for {school} yet. The school's office can help: {phone}.",
     "Schoolo doesn't have that for the magnet schools yet. Your school's office can help."
    ],
    "topics": [
     {
      "id": "closings_how",
      "always": true,
      "patterns": [
       "\\b(how|where)\\b.{0,40}\\b(find out|know|hear|told|notified|announce\\w*|check|posted)\\b.{0,60}\\b(clos\\w+|snow|delay\\w*|cancel\\w*)\\b",
       "\\b(snow|clos\\w+|delay\\w*|emergency)\\b.{0,40}\\b(alerts?|call|calls|text|notif\\w+|announce\\w*|hotline|number)\\b",
       "\\bsnow day (policy|procedure|call|rules?)\\b"
      ],
      "answers": [
       {
        "text": "The magnet schools post closings, delayed openings and early dismissals on the district website, and the central office sends an automated call. They ask families not to phone the school on those days. Schoolo can't see these closings, so check the website.",
        "source": "the schools' 2026-27 handbooks",
        "url": "https://www.mcmsnj.net/",
        "read": "2026-12-30",
        "more": [
         "https://docs.google.com/document/d/1g4w0zgLRW-M5HnXO2di48Jy6VTGgWpGLub38w6pMqTk/edit"
        ]
       }
      ]
     },
     {
      "id": "snow_days",
      "always": true,
      "patterns": [
       "\\b(how many|any|are there)\\b.{0,30}\\b(snow|emergency)( closing)? days?\\b",
       "\\b(snow|emergency)( closing)? days?\\b.{0,30}\\b(left|used|built|remaining|allowed|make ?up|made up)\\b",
       "\\bmake ?up\\b.{0,20}\\bdays?\\b",
       "\\badd(ed)? (days|to the end)\\b"
      ],
      "answers": [
       {
        "text": "The 2026-27 calendar allows for 3 emergency closing days. After more than 3, days are added from June 23 to 29. If more than 5 extra days are needed, they come out of spring recess, starting with April 2 and moving backward. Schoolo can't see how many have been used.",
        "source": "the 2026-27 district calendar",
        "url": "https://www.mcmsnj.net/district-calendar",
        "read": "2026-12-30",
        "until": "2027-06-30"
       }
      ]
     },
     {
      "id": "magnet",
      "patterns": [
       "\\b(apply|applying|applications?|open houses?|info(rmation)? (night|session)|admissions?|entrance (exam|test)|admission test|assessment test|get in(to)?|acceptance|accepted|wait(ing)? ?list|interview)\\b"
      ],
      "not": [
       "\\b(college|colleges|university|working papers|ap|psat|sat|job)\\b"
      ],
      "answers": [
       {
        "text": "Edison Academy takes 8th graders who live in Middlesex County and finish a full year of Algebra 1 before 9th grade. Applications for fall 2027 were due November 25, 2026, and late ones aren't accepted. Applicants hear by the end of January whether they qualify, and those who interview get a decision in March.",
        "source": "Edison Academy's admissions FAQ",
        "url": "https://eams.mcmsnj.net/admissions/faqs",
        "read": "2026-12-30",
        "schools": [
         "mcms-ea"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "Woodbridge Academy takes 8th graders who live in Middlesex County. They need a full year of Algebra 1, and Geometry, which the school offers in summer. Late applications aren't accepted. Qualifying applicants are interviewed in February or March. For this year's dates, call {phone}.",
        "source": "Woodbridge Academy's admissions FAQ",
        "url": "https://wams.mcmsnj.net/admissions/faq",
        "read": "2026-12-30",
        "schools": [
         "mcms-wa"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "Innovation Magnet School opened in fall 2026 and has no entrance exam. Applications for the 2027-28 school year are open from October 1, 2026 to April 1, 2027, on the district's online application.",
        "source": "Innovation Magnet School's page",
        "url": "https://www.mcmsnj.net/innovation-magnet-school",
        "read": "2026-12-30",
        "schools": [
         "mcms-im"
        ],
        "more": [
         "https://mcmsnj.enrollwise.com/en"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "Families apply on the district's online application. The two academies, Edison and Woodbridge, have an admissions test and a November deadline. For {school}, the admissions pages Schoolo read give no dates, so call {phone}.",
        "source": "the district's admissions page",
        "url": "https://www.mcmsnj.net/admissions",
        "read": "2026-12-30",
        "schools": [
         "mcms-eb",
         "mcms-pa",
         "mcms-pi"
        ],
        "more": [
         "https://mcmsnj.enrollwise.com/en"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "Families apply on the district's online application. Edison Academy and Woodbridge Academy have an admissions test, and Edison Academy's applications closed November 25, 2026. Innovation has no entrance exam and takes applications until April 1, 2027. Name a school for more.",
        "source": "the schools' admissions pages",
        "url": "https://www.mcmsnj.net/admissions",
        "read": "2026-12-30",
        "more": [
         "https://mcmsnj.enrollwise.com/en",
         "https://eams.mcmsnj.net/admissions/faqs"
        ],
        "until": "2027-06-30"
       }
      ]
     },
     {
      "id": "report_absence",
      "answers": [
       {
        "text": "To report an absence at Edison Academy, email ea-attendance@mcmsnj.net or call 732-452-2600.",
        "source": "Edison Academy's website",
        "url": "https://eams.mcmsnj.net",
        "read": "2026-12-30",
        "schools": [
         "mcms-ea"
        ]
       },
       {
        "text": "To report an absence at Woodbridge Academy, call 732-634-5858, ext. 3010, or email AntonielloN@mcmsnj.net.",
        "source": "Woodbridge Academy's website",
        "url": "https://wams.mcmsnj.net",
        "read": "2026-12-30",
        "schools": [
         "mcms-wa"
        ]
       },
       {
        "text": "To report an absence at East Brunswick Magnet School, call 732-254-8700, ext. 1663, or email ebattend@mcmsnj.net.",
        "source": "East Brunswick Magnet School's website",
        "url": "https://ebms.mcmsnj.net",
        "read": "2026-12-30",
        "schools": [
         "mcms-eb"
        ]
       },
       {
        "text": "To report an absence at Piscataway Magnet School, call the main office at 732-985-0717, ext. 2250. If nobody calls, you'll get an automated call about it.",
        "source": "Piscataway Magnet School's 2026-27 Student Handbook",
        "url": "https://docs.google.com/document/d/1g4w0zgLRW-M5HnXO2di48Jy6VTGgWpGLub38w6pMqTk/edit",
        "read": "2026-12-30",
        "schools": [
         "mcms-pi"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "To report an absence at Perth Amboy Magnet School, call the main office at 732-376-6300, ext. 6306. If nobody calls, you'll get an automated call about it.",
        "source": "Perth Amboy Magnet School's Student Handbook (the school still posts the 2025-26 edition)",
        "url": "https://pams.mcmsnj.net/resources/student-resources",
        "read": "2026-12-30",
        "schools": [
         "mcms-pa"
        ]
       },
       {
        "text": "Innovation Magnet School's page doesn't say how to report an absence. Call the school at 732-452-2601.",
        "notPublished": true,
        "schools": [
         "mcms-im"
        ]
       },
       {
        "text": "Each magnet school takes its own absence reports. Name your school, or choose it in Settings, and I'll give you the number.",
        "notPublished": true
       }
      ]
     },
     {
      "id": "phones",
      "answers": [
       {
        "text": "Phones are restricted from the first bell to the last. The district uses an app called Doorman to manage them, and the state allows exceptions for education, medical needs and emergencies. To reach your child during the day, call {school}'s office at {phone}.",
        "source": "the district's cell phone policy page",
        "url": "https://sites.google.com/mcmsnj.net/cellphonepolicy/home",
        "read": "2026-12-30"
       },
       {
        "text": "Phones are restricted from the first bell to the last. The district uses an app called Doorman to manage them, and the state allows exceptions for education, medical needs and emergencies.",
        "source": "the district's cell phone policy page",
        "url": "https://sites.google.com/mcmsnj.net/cellphonepolicy/home",
        "read": "2026-12-30"
       }
      ]
     },
     {
      "id": "reach_child",
      "answers": [
       {
        "text": "Call {school}'s main office at {phone}. Phones are restricted during the school day.",
        "notPublished": true
       }
      ]
     },
     {
      "id": "early_pickup",
      "answers": [
       {
        "text": "At Woodbridge Academy, bring the note to the main office before first period. A parent or guardian signs the student out in person, or an adult on the emergency contact list does. Students who leave for lunch can't come back that day.",
        "source": "Woodbridge Academy's 2026-27 Student Handbook",
        "url": "https://sites.google.com/mcmsnj.net/forstudents/home",
        "read": "2026-12-30",
        "schools": [
         "mcms-wa"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "At Piscataway, bring the note to the main office before first period. A parent or guardian signs the student out. If you can't come, send a note naming who will. Students who leave for lunch can't come back that day.",
        "source": "Piscataway Magnet School's 2026-27 Student Handbook",
        "url": "https://docs.google.com/document/d/1g4w0zgLRW-M5HnXO2di48Jy6VTGgWpGLub38w6pMqTk/edit",
        "read": "2026-12-30",
        "schools": [
         "mcms-pi"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "At Perth Amboy, bring the note to the main office before first period. A parent or guardian signs the student out in person, or an adult on the emergency contact list does. Students who leave for lunch can't come back that day.",
        "source": "Perth Amboy Magnet School's Student Handbook (the school still posts the 2025-26 edition)",
        "url": "https://pams.mcmsnj.net/resources/student-resources",
        "read": "2026-12-30",
        "schools": [
         "mcms-pa"
        ]
       }
      ]
     },
     {
      "id": "late_arrival",
      "answers": [
       {
        "text": "At Woodbridge Academy, the doors close at 8:50 AM. After that, students come in through the main office, sign in and get a late pass.",
        "source": "Woodbridge Academy's 2026-27 Student Handbook",
        "url": "https://sites.google.com/mcmsnj.net/forstudents/home",
        "read": "2026-12-30",
        "schools": [
         "mcms-wa"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "At Piscataway, the doors close at 8:45 AM. After that, students come in through the main office. Anyone who arrives after homeroom signs in there and gets a late pass.",
        "source": "Piscataway Magnet School's 2026-27 Student Handbook",
        "url": "https://docs.google.com/document/d/1g4w0zgLRW-M5HnXO2di48Jy6VTGgWpGLub38w6pMqTk/edit",
        "read": "2026-12-30",
        "schools": [
         "mcms-pi"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "At Perth Amboy, the doors close at 8:45 AM. After that, students come in through the main office. Anyone who arrives after homeroom signs in there and gets a late pass.",
        "source": "Perth Amboy Magnet School's Student Handbook (the school still posts the 2025-26 edition)",
        "url": "https://pams.mcmsnj.net/resources/student-resources",
        "read": "2026-12-30",
        "schools": [
         "mcms-pa"
        ]
       }
      ]
     },
     {
      "id": "lunch_menu",
      "answers": [
       {
        "text": "The magnet schools' menus are on the district's Nutrislice page. Schoolo doesn't have the dishes for each day.",
        "source": "the district's Lunch and Food Services link",
        "url": "https://mcmsnj.nutrislice.com/",
        "read": "2026-12-30"
       }
      ]
     },
     {
      "id": "lunch_time",
      "answers": [
       {
        "text": "At Woodbridge Academy, lunch 1 is 11:15 to 11:45 AM and lunch 2 is 12:00 to 12:30 PM on a regular day.",
        "source": "Woodbridge Academy's 2026-27 Student Handbook",
        "url": "https://sites.google.com/mcmsnj.net/forstudents/home",
        "read": "2026-12-30",
        "schools": [
         "mcms-wa"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "At Piscataway, lunch is in block 2B, 11:10 to 11:51 AM, or block 2C, 11:57 AM to 12:38 PM, on a regular day.",
        "source": "Piscataway Magnet School's 2026-27 Student Handbook",
        "url": "https://docs.google.com/document/d/1g4w0zgLRW-M5HnXO2di48Jy6VTGgWpGLub38w6pMqTk/edit",
        "read": "2026-12-30",
        "schools": [
         "mcms-pi"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "At Perth Amboy, lunch is 11:53 AM to 12:37 PM on a regular day.",
        "source": "Perth Amboy Magnet School's Student Handbook (the school still posts the 2025-26 edition)",
        "url": "https://pams.mcmsnj.net/resources/student-resources",
        "read": "2026-12-30",
        "schools": [
         "mcms-pa"
        ]
       }
      ]
     },
     {
      "id": "forgot_lunch",
      "answers": [
       {
        "text": "A parent can drop something off at Woodbridge Academy's front office, though it may not reach your child quickly. Nobody else can deliver, and food can't come from an outside vendor.",
        "source": "Woodbridge Academy's 2026-27 Student Handbook",
        "url": "https://sites.google.com/mcmsnj.net/forstudents/home",
        "read": "2026-12-30",
        "schools": [
         "mcms-wa"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "A parent can drop something off at Piscataway's front office, though it may not reach your child quickly. Nobody else can deliver, and food can't come from an outside vendor.",
        "source": "Piscataway Magnet School's 2026-27 Student Handbook",
        "url": "https://docs.google.com/document/d/1g4w0zgLRW-M5HnXO2di48Jy6VTGgWpGLub38w6pMqTk/edit",
        "read": "2026-12-30",
        "schools": [
         "mcms-pi"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "A parent can drop something off at Perth Amboy's front office, though it may not reach your child quickly. Nobody else can deliver, and food can't come from an outside vendor.",
        "source": "Perth Amboy Magnet School's Student Handbook (the school still posts the 2025-26 edition)",
        "url": "https://pams.mcmsnj.net/resources/student-resources",
        "read": "2026-12-30",
        "schools": [
         "mcms-pa"
        ]
       }
      ]
     },
     {
      "id": "parent_portal",
      "answers": [
       {
        "text": "The magnet schools use the Genesis Parent Portal for grades and schedules. It's separate from any other district's Genesis account. If you can't get in, ask {school}'s office at {phone}.",
        "source": "the district's Parent Genesis link",
        "url": "https://parents.c2.genesisedu.net/mcmsnj",
        "read": "2026-12-30"
       },
       {
        "text": "The magnet schools use the Genesis Parent Portal for grades and schedules. It's separate from any other district's Genesis account. If you can't get in, ask your school's office.",
        "source": "the district's Parent Genesis link",
        "url": "https://parents.c2.genesisedu.net/mcmsnj",
        "read": "2026-12-30"
       }
      ]
     },
     {
      "id": "where_pickup",
      "also": [
       "\\bpark(ing)?\\b"
      ],
      "answers": [
       {
        "text": "At Woodbridge Academy, students can park only in the lot on Florida Grove Road near the tennis courts in Warren Park, first come, first served. For drop-off and pickup, ask the main office at 732-634-5858.",
        "source": "Woodbridge Academy's 2026-27 Student Handbook",
        "url": "https://sites.google.com/mcmsnj.net/forstudents/home",
        "read": "2026-12-30",
        "schools": [
         "mcms-wa"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "At Piscataway, only juniors and seniors with a parking tag can park, in the student lot. For drop-off and pickup, ask the main office at 732-985-0717.",
        "source": "Piscataway Magnet School's 2026-27 Student Handbook",
        "url": "https://docs.google.com/document/d/1g4w0zgLRW-M5HnXO2di48Jy6VTGgWpGLub38w6pMqTk/edit",
        "read": "2026-12-30",
        "schools": [
         "mcms-pi"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "At Perth Amboy, only juniors and seniors with a parking tag can park, in their assigned spot. For drop-off and pickup, ask the main office at 732-376-6300.",
        "source": "Perth Amboy Magnet School's Student Handbook (the school still posts the 2025-26 edition)",
        "url": "https://pams.mcmsnj.net/resources/student-resources",
        "read": "2026-12-30",
        "schools": [
         "mcms-pa"
        ]
       }
      ]
     },
     {
      "id": "visit_school",
      "answers": [
       {
        "text": "At Piscataway, visitors go to the main office with photo ID for a visitor's pass.",
        "source": "Piscataway Magnet School's 2026-27 Student Handbook",
        "url": "https://docs.google.com/document/d/1g4w0zgLRW-M5HnXO2di48Jy6VTGgWpGLub38w6pMqTk/edit",
        "read": "2026-12-30",
        "schools": [
         "mcms-pi"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "At Perth Amboy, visitors go to the main office with photo ID for a visitor's pass.",
        "source": "Perth Amboy Magnet School's Student Handbook (the school still posts the 2025-26 edition)",
        "url": "https://pams.mcmsnj.net/resources/student-resources",
        "read": "2026-12-30",
        "schools": [
         "mcms-pa"
        ]
       }
      ]
     },
     {
      "id": "buses",
      "always": true,
      "patterns": [
       "\\bbus(es|ing)?\\b",
       "\\btransportation\\b",
       "\\bride to school\\b"
      ],
      "answers": [
       {
        "text": "Schoolo found no bus information on the magnet schools' pages. Ask {school}'s office at {phone}, or the transportation office of the district you live in.",
        "notPublished": true
       },
       {
        "text": "Schoolo found no bus information on the magnet schools' pages. Ask your school's office, or the transportation office of the district you live in.",
        "notPublished": true
       }
      ]
     },
     {
      "id": "superintendent",
      "always": true,
      "patterns": [
       "\\bsuperintendent\\b"
      ],
      "answers": [
       {
        "text": "Jorge E. Diaz is the superintendent of the Middlesex County Magnet Schools. The district office is 732-257-3300.",
        "source": "the schools' 2026-27 handbooks",
        "url": "https://www.mcmsnj.net/",
        "read": "2026-12-30",
        "more": [
         "https://docs.google.com/document/d/1g4w0zgLRW-M5HnXO2di48Jy6VTGgWpGLub38w6pMqTk/edit"
        ],
        "until": "2027-06-30"
       }
      ]
     },
     {
      "id": "working_papers",
      "always": true,
      "patterns": [
       "\\bworking papers?\\b",
       "\\bwork permit\\b"
      ],
      "answers": [
       {
        "text": "New Jersey handles working papers online, on the state Department of Labor's site.",
        "source": "Woodbridge Academy's student page",
        "url": "https://sites.google.com/mcmsnj.net/forstudents/home",
        "read": "2026-12-30",
        "more": [
         "https://www.nj.gov/labor/youngworkers/find-a-job/working-papers/getstarted.shtml"
        ]
       }
      ]
     },
     {
      "id": "principal",
      "always": true,
      "patterns": [
       "\\b(principal|vice principal|assistant principal)s?\\b"
      ],
      "answers": [
       {
        "text": "Robert Fuller is Woodbridge Academy's principal and Jamie Wasco is vice principal. The main office is 732-634-5858.",
        "source": "Woodbridge Academy's 2026-27 Student Handbook",
        "url": "https://sites.google.com/mcmsnj.net/forstudents/home",
        "read": "2026-12-30",
        "schools": [
         "mcms-wa"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "Nicole Slade is Piscataway Magnet School's principal. The vice principals are Karen Britto Davino, Gary McGeehan and Michael Sullivan. The main office is 732-985-0717.",
        "source": "Piscataway Magnet School's 2026-27 Student Handbook",
        "url": "https://docs.google.com/document/d/1g4w0zgLRW-M5HnXO2di48Jy6VTGgWpGLub38w6pMqTk/edit",
        "read": "2026-12-30",
        "schools": [
         "mcms-pi"
        ],
        "until": "2027-06-30"
       },
       {
        "text": "The 2025-26 handbook lists Brian Bilal as principal and Rhonda Baskerville as vice principal. That may have changed since, so check with the main office at 732-376-6300.",
        "source": "Perth Amboy Magnet School's Student Handbook (the school still posts the 2025-26 edition)",
        "url": "https://pams.mcmsnj.net/resources/student-resources",
        "read": "2026-12-30",
        "schools": [
         "mcms-pa"
        ]
       },
       {
        "text": "Schoolo doesn't have staff names for {school}. The office is {phone}.",
        "notPublished": true
       },
       {
        "text": "Name the school, or choose it in Settings, and I'll tell you what Schoolo has.",
        "notPublished": true
       }
      ]
     },
     {
      "id": "promotion",
      "answers": [
       {
        "text": "Graduation is June 22, 2027, the last day of school, with a 1:30 PM dismissal. The calendar doesn't give a time or place for each school.",
        "source": "the 2026-27 district calendar",
        "url": "https://www.mcmsnj.net/district-calendar",
        "read": "2026-12-30",
        "until": "2027-06-30"
       }
      ]
     },
     {
      "id": "calendar_link",
      "answers": [
       {
        "text": "The 2026-27 calendar is on the district's calendar page. The dates in Schoolo were typed in from it.",
        "source": "the district calendar page",
        "url": "https://www.mcmsnj.net/district-calendar",
        "read": "2026-12-30"
       }
      ]
     }
    ]
   },
   "facts": [
    {
     "id": "mcms-programs",
     "title": "Career programs",
     "text": "The Middlesex County Magnet Schools teach career programs alongside regular high school classes, at six campuses. Each program's page is on the district website, with the campus that offers it. County residents pay no tuition.",
     "url": "https://www.mcmsnj.net/career-programs",
     "schoolId": "",
     "tags": [
      "programs",
      "career",
      "majors",
      "tuition"
     ],
     "audience": "parents"
    }
   ],
   "alertFeedUrl": null,
   "schoolFeedUrls": {},
   "alerts": []
  }
 ]
};
