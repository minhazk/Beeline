// Next-train Live Activities. The app registers each one it starts with its push token, what it
// follows (a line, the station you board at and the one you get off at) and when it ends. At a
// saved line's travel times the server starts one itself, with the phone's push-to-start token,
// listening on a broadcast channel of its own, so it needs nothing more from the phone (a token
// for updates only comes once iOS wakes Beeline, which it may not do for many minutes). Every
// minute the server asks TfL for that station's trains and pushes the next few, with where each
// is going and from which platform, and ends it when its time is up. A push goes each minute the
// trains are there, so the minutes the card shows stay right; news (a train gone, a cancellation,
// trouble on the way) goes at once.

import { broadcast, canPush, createChannel, deleteChannel, send, type Sent, type TokenMemo } from "./apns.ts";
import { maxPushes, tflRequests, type Env } from "./checks.ts";
import { inGroups, lineCatalog, lineChecks, stationChecks } from "./linechecks.ts";
import { brief, ends } from "./brief.ts";
import { colourFor, pillName, symbolFor } from "./lines.ts";
import { keyFor, loadLineMaps, type LineMap } from "./linemap.ts";
import { issuesFor, sectionStations } from "./match.ts";
import type { Push } from "./push.ts";
import { activeWindows, instant, localTime, lockScreenOf, wayOf } from "./schedule.ts";
import { FOLLOWED_MODES, nextTrains, predictions, type Prediction, type Train } from "./trains.ts";
import type { LineStatus, StationDisruption, TfLAccess } from "./tfl.ts";
import type { Alert, Environment, Issue, Segment, Severity, TimeWindow } from "./types.ts";

/** What the Live Activity shows, as the app's NextTrainAttributes.ContentState decodes it.
 * BeelineTests/Fixtures/next-train-contract.json is the example both sides test against. */
export interface ContentState {
  trains: Train[];
  /** Trouble on the way, in a few words: "Severe delays". */
  notice?: string;
  /** That trouble drawn: where on your ride it is and why. Builds before it show the notice alone. */
  trouble?: Trouble;
  /** Seconds since 1970. */
  updated: number;
  live: boolean;
}

/** What the card for trouble on the way shows besides the notice. */
export interface Trouble {
  severity: Severity;
  /** The ends of the stretch TfL names: "Leytonstone", "Hainault". */
  from?: string;
  to?: string;
  /** "Signal failure at Leytonstone". */
  cause?: string;
  /** Where it is on your ride, as shares of the way from where you board to where you get off:
   * [0.4, 1] is the last three fifths. Absent when TfL names no stretch, or one that can't be
   * placed: then it's the whole ride. */
  span?: [number, number];
}

/** The Live Activity's fixed part, for one the server starts (NextTrainAttributes). */
export interface Attributes {
  key: string;
  line: string;
  symbol: string;
  color?: string;
  stop: string;
  towards?: string;
  follow: Segment;
  /** Seconds since 1970. */
  ends: number;
  /** The server's reference for one it keeps up to date on a channel, for the app to say it's
   * been dismissed (DELETE /v1/activities/{ref}). */
  ref?: string;
}

const sec = (ms: number) => Math.floor(ms / 1000);
const MINUTE = 60_000;
const PREDICTION_LIFETIME = 2 * MINUTE;

// MARK: What to show

/** The stations between where you board and where you get off, in order, as an alert's
 * segment lists them, so trouble on the way is judged as alerts judge it. */
export function withStations(follow: Segment, map: LineMap): Segment {
  const from = follow.from && keyFor(map, follow.from.id), to = follow.to && keyFor(map, follow.to.id);
  if (!from || !to) return follow;
  let best: string[] | undefined;
  for (const route of map.routes) {
    const i = route.indexOf(from), j = route.indexOf(to);
    if (i < 0 || j < 0 || i === j) continue;
    const run = i < j ? route.slice(i, j + 1) : route.slice(j, i + 1).reverse();
    if (!best || run.length < best.length) best = run;
  }
  if (!best) return follow;
  return { ...follow, stations: best.map((key) => map.places.get(key)?.ids.join("|") ?? key) };
}

/** "Central line: severe delays" → "Severe delays"; a station's closure keeps its name. */
export function shortNotice(title: string, lineName: string): string {
  const text = title.startsWith(`${lineName}: `) ? title.slice(lineName.length + 2) : title;
  const said = text.charAt(0).toUpperCase() + text.slice(1);
  return said.length > 40 ? `${said.slice(0, 39).trimEnd()}…` : said;
}

/** The card's part of an issue: its stretch placed on the ride, when the line's order has it. */
export function troubleFor(issue: Issue, ride: Segment, map: LineMap | undefined): Trouble {
  const { from, to, cause, sections } = brief(issue);
  const trouble: Trouble = { severity: issue.severity, ...(from && to ? { from, to } : {}), ...(cause ? { cause } : {}) };
  if (!map || ride.stations.length < 2) return trouble;
  const keys = ride.stations.map((ids) => keyFor(map, ids));
  // Of the stretches the notice names, the first that your ride is on.
  for (const section of sections) {
    const covered = sectionStations(map, section);
    const hit = keys.map((key) => !!key && !!covered?.has(key));
    const first = hit.indexOf(true), last = hit.lastIndexOf(true);
    if (first < 0) continue;
    const share = (i: number) => Math.round((i / (hit.length - 1)) * 100) / 100;
    return { ...trouble, ...ends(section), span: [share(first), share(last)] };
  }
  return trouble;
}

/** Everything needed to say what each of these follows shows now: one request per station and
 * line for the trains, the line's station order, and TfL's status for trouble on the way, within
 * what the invocation may still ask (`tfl`). A follow whose trains TfL didn't give comes back
 * undefined, and keeps what it last showed; one whose trouble TfL didn't say keeps the notice and
 * card it showed (`before`), rather than clearing it and putting it back a minute later. */
export async function lookup(env: Env, follows: Segment[], now: number, tfl: TfLAccess): Promise<(follow: Segment, before?: ContentState) => ContentState | undefined> {
  const maps = await loadLineMaps(follows.map((f) => f.line.id), tfl, now);
  const boards = new Map<string, Prediction[]>();
  const at = (f: Segment) => `${f.line.id}|${f.mode}|${f.from?.id}`;
  await inGroups([...new Map(follows.map((f) => [at(f), f])).values()], async (f) => {
    try { boards.set(at(f), await predictions(f.line.id, f.mode, f.from!.id, tfl)); }
    catch (error) { console.error("trains unavailable", f.line.id, String(error)); }
  });
  let lines: LineStatus[] = [], stations: StationDisruption[] = [];
  // Lines and modes whose trouble TfL didn't say this time: every one, until it does.
  let unknownLines: Set<string> | undefined, unknownModes: Set<string> | undefined;
  try {
    const catalog = await lineCatalog(tfl);
    const [lineReport, stationReport] = await Promise.all([lineChecks(follows, catalog, tfl), stationChecks(follows, tfl)]);
    [lines, stations, unknownLines, unknownModes] = [lineReport.lines, stationReport.stations, lineReport.missing, stationReport.missing];
  } catch {
    // Trouble is extra: the trains still go out without it.
  }
  return (follow, before) => {
    const map = maps.get(follow.line.id), board = boards.get(at(follow));
    if (!map || !board) return undefined;
    const segment = withStations(follow, map);
    const ride: Alert = { id: "live", name: "", days: [1, 2, 3, 4, 5, 6, 7], windows: [{ start: 0, end: 1439 }], minorDelays: true, segments: [segment], direction: "out" };
    const known = unknownLines !== undefined && !unknownLines.has(follow.line.id) && !unknownModes!.has(follow.mode);
    const [issue] = known ? issuesFor(ride, lines, stations, { at: now }, maps) : [];
    const notice = known ? issue && shortNotice(issue.title, follow.line.name) : before?.notice;
    const trouble = known ? issue && troubleFor(issue, segment, map) : before?.trouble;
    return {
      trains: nextTrains(board, follow, map, now),
      ...(notice ? { notice } : {}),
      ...(notice && trouble ? { trouble } : {}),
      updated: sec(now),
      live: true,
    };
  };
}

/** Whether what's shown has changed enough to push, and how urgently: 10 when the train you're
 * after has gone or moved or been cancelled; 5 for the later ones, delays and trouble, and once a
 * minute while there are trains, so the minutes to each that the card shows stay right; none
 * when it's the same and was sent under a minute ago. A push sets when the phone next looks again
 * (`stale-date`), so one goes out each time the first train leaves. */
export function urgency(before: ContentState | undefined, after: ContentState, now: number): 0 | 5 | 10 {
  if (!before) return 10;
  const [gone] = before.trains;
  if (gone && gone.at * 1000 <= now) return 10;
  const same = (a?: Train, b?: Train) =>
    !!a && !!b && Math.abs(a.at - b.at) < 60 && a.cancelled === b.cancelled && (a.late ?? 0) === (b.late ?? 0);
  const [a, b] = [before.trains.slice(0, 3), after.trains.slice(0, 3)];
  if (!same(a[0], b[0]) && (a.length || b.length)) return 10;
  if (a.length !== b.length || a.some((t, i) => !same(t, b[i])) || before.notice !== after.notice || JSON.stringify(before.trouble) !== JSON.stringify(after.trouble)) return 5;
  // A minute on: each train's "4 min" is a minute less.
  if (b.length && now - before.updated * 1000 >= MINUTE - 5_000) return 5;
  return 0;
}

/** Mark the card stale when the first displayed train leaves or the live predictions age out.
 * Keep this in sync with NextTrainAttributes.ContentState.staleDate. */
export function staleDate(state: ContentState, now: number): number {
  const first = state.trains.find((t) => t.at * 1000 >= now - 15_000);
  const departureDeadline = first ? first.at + 30 : sec(now) + 600;
  const freshnessDeadline = state.live && state.trains.length ? state.updated + sec(PREDICTION_LIFETIME) : sec(now) + 15 * 60;
  return Math.min(departureDeadline, freshnessDeadline);
}

export function updatePush(state: ContentState, priority: 5 | 10, now: number): Push {
  return {
    type: "liveactivity",
    payload: { aps: { timestamp: sec(now), event: "update", "content-state": state, "stale-date": staleDate(state, now) } },
    priority,
    expiration: sec(now) + 120,
  };
}

export function endPush(state: ContentState | undefined, now: number): Push {
  return {
    type: "liveactivity",
    payload: { aps: { timestamp: sec(now), event: "end", "content-state": state ?? { trains: [], updated: sec(now), live: false }, "dismissal-date": sec(now) } },
    priority: 10,
    expiration: sec(now) + 3600,
  };
}

/** Starts one. On a `channel`, it listens there for updates; otherwise iOS gives it a push token,
 * which the app passes on when iOS wakes it. */
export function startPush(attributes: Attributes, state: ContentState, now: number, channel?: string): Push {
  return {
    type: "liveactivity",
    payload: {
      aps: {
        timestamp: sec(now),
        event: "start",
        "attributes-type": "NextTrainAttributes",
        attributes,
        "content-state": state,
        "stale-date": staleDate(state, now),
        // iOS 18 and later: where the started one hears its updates.
        ...(channel ? { "input-push-channel": channel } : { "input-push-token": 1 }),
        // Starting one needs an alert; no sound, so it lights the screen and no more.
        alert: { title: `${attributes.line} from ${attributes.stop}`, body: attributes.towards ? `Next trains to ${attributes.towards}` : "Next trains" },
      },
    },
    priority: 10,
    expiration: sec(now) + 300,
  };
}

// MARK: Starting at your travel times

export { colourFor, pillName, symbolFor };

/** What a time of a saved line follows: its first stretch going out, its last coming back. Nil
 * for a whole-line alert, which has no station to board at, or a line TfL has no times for. */
export function followFor(alert: Alert, window: TimeWindow): Segment | undefined {
  const back = wayOf(alert, window) === "back";
  const segment = back ? alert.segments.at(-1) : alert.segments[0];
  if (!segment?.from || !segment.to || !FOLLOWED_MODES.has(segment.mode)) return undefined;
  const destination = back ? segment.returnDestination : segment.destination;
  return { ...(destination ? { destination } : {}), line: segment.line, mode: segment.mode, from: back ? segment.to : segment.from, to: back ? segment.from : segment.to, stations: [] };
}

/** When the time you're in started and ends (ms), today's or, after midnight, yesterday's. */
export function span(window: TimeWindow, now: number, timeZone: string): { from: number; to: number } {
  const t = localTime(now, timeZone);
  const overnight = window.end <= window.start;
  const day = overnight && t.minutes < window.end ? t.day - 1 : t.day;
  return {
    from: instant(t.year, t.month, day, window.start, timeZone),
    to: instant(t.year, t.month, day, overnight ? window.end + 1440 : window.end, timeZone),
  };
}

export function attributesFor(alert: Alert, follow: Segment, ends: number, ref?: string): Attributes {
  const colour = colourFor(follow.line.id, follow.mode);
  return {
    key: `alert:${alert.id}`,
    line: pillName(follow.line.name),
    symbol: symbolFor(follow.mode),
    ...(colour ? { color: colour } : {}),
    stop: follow.from!.name,
    towards: follow.to!.name,
    follow,
    ends: sec(ends),
    ...(ref ? { ref } : {}),
  };
}

export interface StartRow {
  token: string;
  environment: Environment;
  /** The watched station the phone last said it's at: `{"id","since"}`. */
  at_station?: string | null;
  secret_hash?: string;
  enrollment_hash?: string;
  time_zone: string;
  alerts: string;
  start_token: string;
  /** Each time started, as "alert id@when it began" (ms), to when it ends. */
  started: string;
  state: string;
}

interface Due {
  device: StartRow;
  alert: Alert;
  follow: Segment;
  occurrence: string;
  ends: number;
}

/** Saved lines set to start a Live Activity, whose travel time has begun and has more than ten
 * minutes left, and that haven't had one this time; one a run for each alert. A phone whose
 * invitation has been taken out (its day's grace, `revoked`) has none started. */
export function dueStarts(devices: StartRow[], now: number): Due[] {
  return devices.flatMap((device) => {
    const alerts = JSON.parse(device.alerts) as Alert[];
    const started = startedTimes(device.started);
    if ((JSON.parse(device.state || "{}") as { revoked?: number }).revoked !== undefined) return [];
    return alerts.flatMap((alert) => {
      for (const window of activeWindows(alert, now, device.time_zone)) {
        const mode = lockScreenOf(alert, window);
        if (mode === "off") continue;
        const { from, to } = span(window, now, device.time_zone);
        const occurrence = `${alert.id}@${from}`;
        const follow = followFor(alert, window);
        if (!follow || started[occurrence] !== undefined || to - now < 10 * MINUTE) continue;
        // One that starts at the station: as its time begins only when the phone is there already
        // (getting there later starts it through startNow).
        const atStation = mode === "station";
        if (atStation && stationOf(device, now) !== stationKey(follow.from!.id)) continue;
        return [{ device, alert, follow, occurrence, ends: atStation ? Math.max(to, now + AT_STATION) : to }];
      }
      return [];
    });
  });
}

/** TfL's first id for a station, as the phone watches it: "910GLIVSTLL|910GLIVST" → "910GLIVSTLL". */
export const stationKey = (id: string) => id.split("|")[0];

/** How long a phone's word that it's at a station holds without another: a day's work. */
const AT_STATION_HOLDS = 16 * 60 * MINUTE;

/** The watched station the phone said it's at, if it said so recently enough. */
export function stationOf(device: Pick<StartRow, "at_station">, now: number): string | undefined {
  try {
    const at = JSON.parse(device.at_station || "null") as { id?: unknown; since?: unknown } | null;
    return at && typeof at.id === "string" && typeof at.since === "number" && now - at.since < AT_STATION_HOLDS ? at.id : undefined;
  } catch { return undefined; }
}

const startedTimes = (text: string): Record<string, number> => {
  try {
    const parsed = JSON.parse(text || "{}") as Record<string, unknown>;
    return Object.fromEntries(Object.entries(parsed).filter((e): e is [string, number] => typeof e[1] === "number"));
  } catch { return {}; }
};

// MARK: Starting one

/** Whether APNs makes channels in each environment, asked of D1 once a run: when it refused one
 * for want of the Broadcast capability, not again for an hour. */
function channelGate(env: Env, now: number) {
  const known = new Map<Environment, boolean>();
  return {
    async off(environment: Environment) {
      if (!known.has(environment)) {
        const off = await env.DB.prepare("SELECT updated_at FROM meta WHERE key = ?1").bind(NO_CHANNELS(environment)).first<{ updated_at: number }>();
        known.set(environment, !!off && now - off.updated_at < 60 * MINUTE);
      }
      return known.get(environment)!;
    },
    async refuse(environment: Environment) {
      known.set(environment, true);
      await env.DB.prepare("INSERT INTO meta (key, value, updated_at) VALUES (?1, '', ?2) ON CONFLICT(key) DO UPDATE SET updated_at = ?2")
        .bind(NO_CHANNELS(environment), now).run();
    },
  };
}

interface Start {
  device: StartRow;
  alert: Alert;
  follow: Segment;
  /** The travel time it's for, "alert id@when it began", so that time doesn't start another. */
  occurrence?: string;
  ends: number;
}

/** Starts one on the phone with its push-to-start token, on a channel of its own when APNs makes
 * one, in place of any the server started for the same saved line that's still showing. At most
 * `pushes` requests to APNs; says how many it made. */
async function startOne(env: Env, start: Start, state: ContentState, now: number, memo: TokenMemo, gate: ReturnType<typeof channelGate>, pushes: number):
  Promise<{ used: number; started: boolean }> {
  const { device } = start;
  let used = 0;
  // A channel of its own, so the server can keep it up to date from the first minute.
  let channel: string | undefined;
  const channels = !!device.secret_hash && !!device.enrollment_hash && !(await gate.off(device.environment));
  // Without room for the channel too, wait for the next run rather than start one it can't follow.
  if (channels && pushes < 2) return { used, started: false };
  if (channels) {
    used++;
    const made = await createChannel(env, device.environment, now, memo).catch((error) => ({ channel: undefined, status: 0, reason: String(error) }));
    channel = made.channel;
    if (!channel) {
      console.error("Live Activity channel refused", made.status, made.reason);
      if (made.reason === "FeatureNotEnabled" || made.reason === "BroadcastFeatureNotEnabled") await gate.refuse(device.environment);
    }
  }
  const ref = channel ? hex(crypto.getRandomValues(new Uint8Array(32))) : undefined;
  used++;
  let sent: Sent;
  try {
    sent = await send(env, device.start_token, device.environment, startPush(attributesFor(start.alert, start.follow, start.ends, ref), state, now, channel), now, memo);
  } catch (error) {
    // Not known to have reached Apple: its channel goes, and the next run tries again.
    if (channel) await deleteChannel(env, device.environment, channel, now, memo).catch(() => false);
    throw error;
  }
  if (sent.status !== 200 && channel) await deleteChannel(env, device.environment, channel, now, memo).catch(() => false);
  if (dead(sent)) {
    await env.DB.prepare("UPDATE devices SET start_token = NULL WHERE token = ?1 AND start_token = ?2").bind(device.token, device.start_token).run();
    return { used, started: false };
  }
  if (sent.status !== 200) {
    console.error("Live Activity start refused", sent.status, sent.reason);
    return { used, started: false };
  }
  if (channel && ref) {
    // The one it replaces on the phone ends at the next run, and its channel goes with it.
    await env.DB.prepare("UPDATE activities SET ends_at = ?3 WHERE device = ?1 AND alert = ?2 AND channel IS NOT NULL AND ends_at > ?3")
      .bind(device.token, start.alert.id, now).run();
    await env.DB.prepare(
      `INSERT INTO activities (token, environment, follow, ends_at, state, updated_at, secret_hash, enrollment_hash, channel, device, alert)
       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)`,
    ).bind(ref, device.environment, JSON.stringify(start.follow), start.ends, JSON.stringify(state), now, device.secret_hash, device.enrollment_hash, channel,
      device.token, start.alert.id).run();
  }
  if (start.occurrence) {
    // Read again: another start for the same phone may have been recorded meanwhile. Times
    // that have ended are forgotten.
    const current = await env.DB.prepare("SELECT started FROM devices WHERE token = ?1").bind(device.token).first<{ started: string }>();
    const started = { ...startedTimes(current?.started ?? ""), [start.occurrence]: start.ends };
    for (const [key, ends] of Object.entries(started)) if (ends <= now) delete started[key];
    await env.DB.prepare("UPDATE devices SET started = ?1 WHERE token = ?2").bind(JSON.stringify(started), device.token).run();
  }
  return { used, started: true };
}

/** How long one started on getting to the station lasts at least, when its travel time is nearly
 * over: you've only just arrived. */
const AT_STATION = 45 * MINUTE;

/** The phone asks for one now. On getting to the station (`anyTime` false) it starts only during
 * one of the saved line's travel times set to start that way, once a time, and lasts to the end of
 * that time (45 minutes at least). From a Shortcut (`anyTime`) it starts whenever asked, in place
 * of one showing: during a travel time for that time, otherwise for 90 minutes, the way asked or
 * else out. `way` picks between times going different ways that are both on now; `station`, the times that board where the phone is. */
export async function startNow(env: Env, device: StartRow, alert: Alert, options: { way?: "out" | "back"; station?: string; anyTime: boolean }, now: number):
  Promise<{ status: 200 | 400 | 409 | 503; started: boolean; reason?: string }> {
  const windows = activeWindows(alert, now, device.time_zone)
    .filter((w) => options.anyTime || lockScreenOf(alert, w) === "station")
    .filter((w) => !options.way || (wayOf(alert, w) === "back") === (options.way === "back"))
    .filter((w) => !options.station || stationKey(followFor(alert, w)?.from?.id ?? "") === options.station);
  let follow: Segment | undefined, ends: number, occurrence: string | undefined;
  if (windows.length) {
    const window = windows.find((w) => followFor(alert, w)) ?? windows[0];
    const { from, to } = span(window, now, device.time_zone);
    follow = followFor(alert, window);
    occurrence = `${alert.id}@${from}`;
    ends = Math.max(to, now + AT_STATION);
    if (!options.anyTime && startedTimes(device.started)[occurrence] !== undefined) return { status: 200, started: false, reason: "Already shown this time" };
  } else if (options.anyTime) {
    follow = followFor(alert, { start: 0, end: 1, direction: options.way ?? "out" });
    ends = now + 90 * MINUTE;
  } else {
    return { status: 409, started: false, reason: "Not during one of this line's travel times set to start at the station" };
  }
  if (!follow) return { status: 400, started: false, reason: "TfL has no live times for this line" };
  const tfl = { key: env.TFL_APP_KEY, ops: tflRequests(env, 3) };
  const state = (await lookup(env, [follow], now, tfl))(follow);
  if (!state) return { status: 503, started: false, reason: "TfL didn't give the trains just now. Try again in a minute." };
  const { started } = await startOne(env, { device, alert, follow, occurrence, ends }, state, now, {}, channelGate(env, now), 3);
  return started ? { status: 200, started: true } : { status: 503, started: false, reason: "Apple didn't take it. Try again in a minute." };
}

// MARK: Every minute

interface ActivityRow {
  token: string;
  environment: Environment;
  follow: string;
  alert: string | null;
  saved_alerts: string | null;
  ends_at: number;
  state: string;
  /** The broadcast channel of one the server started; null for one the phone registered. */
  channel: string | null;
}

const parse = (state: string): ContentState | undefined => {
  try { return state ? (JSON.parse(state) as ContentState) : undefined; } catch { return undefined; }
};

/** A token APNs will never take again: the activity ended on the phone, or the app was deleted. */
const dead = (r: Sent) => r.gone || r.status === 410 || r.reason === "BadDeviceToken";

/** Sends to the Live Activity, on its channel or to its token. */
const deliver = (env: Env, row: ActivityRow, push: Push, now: number, memo: TokenMemo) =>
  row.channel ? broadcast(env, row.channel, row.environment, push, now, memo) : send(env, row.token, row.environment, push, now, memo);

const hex = (bytes: Uint8Array) => Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");

/** A channel row's state once its end has gone out. */
const ENDED = "ended";
/** How long a channel stays after its end, so the end, kept as its latest message, reaches a phone
 * that was offline then. */
const CHANNEL_KEPT = 60 * MINUTE;

/** Channels APNs won't make (the App ID's Broadcast capability is off): not asked again for an
 * hour, and the old way (a token from the phone) used meanwhile. */
const NO_CHANNELS = (environment: Environment) => `no_channels:${environment}`;

/** One run at a time: a run still going (APNs or TfL slow) when the next minute's begins would
 * push the same news, and start the same Live Activity, twice. By the clock, as the alerts' run. */
const LIVE_LEASE = 55_000;

export async function runActivities(env: Env, now = Date.now()): Promise<{ followed: number; sent: number; started: number; ended: number }> {
  const result = { followed: 0, sent: 0, started: 0, ended: 0 };
  // Without the push key nothing can be shown, so nothing is asked of TfL.
  if (!canPush(env)) return result;
  const turn = Date.now();
  const claimed = await env.DB.prepare(`INSERT INTO meta (key, value, updated_at) VALUES ('live_run', '', ?1)
    ON CONFLICT(key) DO UPDATE SET updated_at = ?1 WHERE meta.updated_at < ?1 - ${LIVE_LEASE}`).bind(turn).run();
  if (!claimed.meta?.changes) return result;
  try {
    return await runActivitiesTurn(env, now, result);
  } finally {
    await env.DB.prepare("UPDATE meta SET updated_at = 0 WHERE key = 'live_run' AND updated_at = ?1").bind(turn).run().catch(() => {});
  }
}

async function runActivitiesTurn(env: Env, now: number, result: { followed: number; sent: number; started: number; ended: number }) {
  const { results: all } = await env.DB.prepare("SELECT a.token, a.environment, a.follow, a.ends_at, a.state, a.channel, a.alert, d.alerts AS saved_alerts FROM activities a LEFT JOIN devices d ON d.enrollment_hash = a.enrollment_hash AND d.secret_hash = a.secret_hash AND a.alert IS NOT NULL ORDER BY a.token").all<ActivityRow>();
  // A different one first each minute, so when there's more news than one run can push, none
  // waits for good.
  const shift = all.length ? Math.floor(now / MINUTE) % all.length : 0;
  const rows = [...all.slice(shift), ...all.slice(0, shift)];
  const { results: devices } = await env.DB.prepare(
    "SELECT token, environment, time_zone, alerts, start_token, started, state, secret_hash, enrollment_hash, at_station FROM devices WHERE start_token IS NOT NULL",
  ).all<StartRow>();
  // Workers Free gives an invocation 50 requests and 50 D1 queries: at most `maxPushes` pushes a
  // run (ends, updates and starts together), the rest the next minute, and TfL what's left.
  let pushes = maxPushes(env);
  const memo: TokenMemo = {};
  const due = dueStarts(devices, now).slice(0, pushes);
  if (!rows.length && !due.length) return result;

  const live: (ActivityRow & { followed: Segment })[] = [];
  for (const row of rows) {
    if (row.ends_at > now) {
      const followed = JSON.parse(row.follow) as Segment;
      if (row.alert && row.saved_alerts) {
        const saved = (JSON.parse(row.saved_alerts) as Alert[]).find(a => a.id === row.alert);
        if (saved) {
          const ride = (["out", "back"] as const).map(direction => followFor(saved, { start: 0, end: 1, direction }))
            .find(f => f && f.line.id === followed.line.id && f.from?.id === followed.from?.id && f.to?.id === followed.to?.id);
          if (ride) followed.destination = ride.destination;
        }
      }
      live.push({ ...row, followed });
      continue;
    }
    // Ended an hour ago, its last message kept for a phone that was offline: the channel goes
    // now, or is given up on after a day of trying.
    if (row.channel && row.state === ENDED && now - row.ends_at < CHANNEL_KEPT) continue;
    if (pushes <= 0) continue;
    pushes--;
    if (row.channel && row.state === ENDED) {
      const gone = await deleteChannel(env, row.environment, row.channel, now, memo).catch(() => false);
      if (gone || now - row.ends_at > 24 * 60 * MINUTE) await env.DB.prepare("DELETE FROM activities WHERE token = ?1").bind(row.token).run();
      else console.error("Live Activity channel not taken away yet");
      continue;
    }
    // Its time is up: off the Lock Screen. A token is forgotten whether or not APNs took it; a
    // channel is kept a while longer.
    if (row.channel) await env.DB.prepare("UPDATE activities SET state = ?3 WHERE token = ?1 AND ends_at = ?2").bind(row.token, row.ends_at, ENDED).run();
    else await env.DB.prepare("DELETE FROM activities WHERE token = ?1 AND ends_at = ?2").bind(row.token, row.ends_at).run();
    try { await deliver(env, row, endPush(parse(row.state), now), now, memo); } catch {}
    result.ended++;
  }
  if (!live.length && !due.length) return result;

  const tfl = { key: env.TFL_APP_KEY, ops: tflRequests(env, maxPushes(env)) };
  const show = await lookup(env, [...live.map((r) => r.followed), ...due.map((d) => d.follow)], now, tfl);

  for (const row of live) {
    const state = show(row.followed, parse(row.state));
    if (!state) continue;
    result.followed++;
    const priority = urgency(parse(row.state), state, now);
    if (!priority || pushes <= 0) continue;
    pushes--;
    try {
      const sent = await deliver(env, row, updatePush(state, priority, now), now, memo);
      if (dead(sent)) {
        await env.DB.prepare("DELETE FROM activities WHERE token = ?1").bind(row.token).run();
        continue;
      }
      if (sent.status !== 200) {
        console.error("Live Activity update refused", sent.status, sent.reason);
        continue;
      }
      result.sent++;
      await env.DB.prepare("UPDATE activities SET state = ?1 WHERE token = ?2 AND ends_at = ?3")
        .bind(JSON.stringify(state), row.token, row.ends_at).run();
    } catch (error) {
      console.error("Live Activity update failed", String(error));
    }
  }

  const gate = channelGate(env, now);
  for (const start of due) {
    const state = show(start.follow);
    if (!state || pushes <= 0) continue;
    try {
      const { used, started } = await startOne(env, start, state, now, memo, gate, pushes);
      pushes -= used;
      if (started) result.started++;
    } catch (error) {
      console.error("Live Activity start failed", String(error));
    }
  }
  return result;
}
