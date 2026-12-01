import assert from "node:assert/strict";
import { timingSafeEqual } from "node:crypto";
import { afterEach, test } from "node:test";
import { attributesFor, dueStarts, followFor, runActivities, shortNotice, staleDate, startPush, troubleFor, updatePush, urgency, withStations, type ContentState } from "../src/activities.ts";
import type { Env } from "../src/checks.ts";
import worker from "../src/index.ts";
import { forgetLineMaps, parseLineMap } from "../src/linemap.ts";
import type { Alert, Issue } from "../src/types.ts";
import { fixture, sqliteD1 } from "./helpers.ts";
import { alerts as validAlerts } from "../src/validate.ts";

(crypto.subtle as any).timingSafeEqual ??= (a: ArrayBuffer, b: ArrayBuffer) => timingSafeEqual(Buffer.from(a), Buffer.from(b));

/** The recordings' moment: 19:15:46 on Wednesday 25 November 2026. */
const NOW = Date.parse("2026-11-25T19:15:46Z");
const s = (ms: number) => Math.floor(ms / 1000);
const contract = () => fixture("next-train-contract.json");

const commute: Alert = {
  id: "commute", name: "Commute", days: [1, 2, 3, 4, 5], minorDelays: true, direction: "out", liveActivity: true,
  windows: [{ start: 19 * 60, end: 20 * 60 }, { start: 7 * 60 + 30, end: 9 * 60 + 30, direction: "back" }],
  segments: [
    { line: { id: "central", name: "Central line" }, mode: "tube", from: { id: "940GZZLURBG", name: "Redbridge" }, to: { id: "940GZZLULVT", name: "Liverpool Street" }, stations: [] },
    { line: { id: "elizabeth", name: "Elizabeth line" }, mode: "elizabeth-line", from: { id: "910GLIVSTLL|910GLIVST", name: "Liverpool Street" }, to: { id: "910GPADTLL", name: "Paddington" }, stations: [] },
  ],
};

const realFetch = globalThis.fetch;
afterEach(() => { globalThis.fetch = realFetch; forgetLineMaps(); });

test("what the server sends is what the app decodes", () => {
  const { attributes, "content-state": state } = contract();
  const follow = followFor(commute, commute.windows[0])!;
  assert.deepEqual(Object.keys(attributesFor(commute, follow, attributes.ends * 1000, attributes.ref)).sort(), Object.keys(attributes).sort());
  assert.deepEqual({ ...attributesFor(commute, follow, attributes.ends * 1000, attributes.ref), key: attributes.key }, attributes);
  assert.equal("ref" in attributesFor(commute, follow, attributes.ends * 1000), false, "only one on a channel has a reference");
  const push = startPush(attributes, state, NOW, "Y2hhbm5lbA==").payload.aps as Record<string, any>;
  assert.equal(push["attributes-type"], "NextTrainAttributes", "the Swift type's name");
  assert.deepEqual(push["content-state"], state);
  assert.equal(push.alert.title, "Central from Redbridge");
  assert.equal(push["input-push-channel"], "Y2hhbm5lbA==", "it listens on its channel");
  assert.equal(push["input-push-token"], undefined);
  const old = startPush(attributes, state, NOW).payload.aps as Record<string, any>;
  assert.equal(old["input-push-token"], 1, "without a channel, or iOS gives the started one no token for updates");
});

test("a time going back follows the last stretch the other way; whole lines and buses follow nothing", () => {
  assert.deepEqual(followFor(commute, commute.windows[1]), {
    line: { id: "elizabeth", name: "Elizabeth line" }, mode: "elizabeth-line",
    from: { id: "910GPADTLL", name: "Paddington" }, to: { id: "910GLIVSTLL|910GLIVST", name: "Liverpool Street" }, stations: [],
  });
  assert.equal(followFor({ ...commute, segments: [{ line: { id: "central", name: "Central line" }, mode: "tube", stations: [] }] }, commute.windows[0]), undefined);
  assert.equal(followFor({ ...commute, segments: [{ ...commute.segments[0], mode: "national-rail" }] }, commute.windows[0]), undefined);
});

test("pushes go out for news only, the train you're after first", () => {
  const train = (minutes: number, extra = {}) => ({ at: s(NOW) + minutes * 60, cancelled: false, ...extra });
  const shown: ContentState = { trains: [train(2), train(8), train(13)], updated: s(NOW), live: true };
  assert.equal(urgency(undefined, shown, NOW), 10);
  assert.equal(urgency(shown, { ...shown, updated: s(NOW) + 30 }, NOW + 30_000), 0, "the same trains half a minute on: nothing");
  assert.equal(urgency(shown, { ...shown, updated: s(NOW) + 60 }, NOW + 60_000), 5, "a minute on: each one's minutes are a minute less");
  assert.equal(urgency({ ...shown, trains: [] }, { ...shown, trains: [], updated: s(NOW) + 60 }, NOW + 60_000), 0, "no trains: nothing to count down");
  assert.equal(urgency(shown, { ...shown, trains: [train(2), train(8.5), train(13)] }, NOW), 0, "under a minute's drift: nothing");
  assert.equal(urgency(shown, { ...shown, trains: [train(4), train(8), train(13)] }, NOW), 10, "yours moved");
  assert.equal(urgency(shown, { ...shown, trains: [train(2, { cancelled: true }), train(8), train(13)] }, NOW), 10, "yours cancelled");
  assert.equal(urgency(shown, { ...shown, trains: [train(2), train(10), train(13)] }, NOW), 5, "a later one moved");
  assert.equal(urgency(shown, { ...shown, notice: "Severe delays" }, NOW), 5);
  assert.equal(urgency(shown, { ...shown, trains: [train(8), train(13), train(17)] }, NOW + 2.5 * 60_000), 10, "yours has gone");
});

test("predictions go stale when the first visible train leaves or the snapshot ages out", () => {
  const state: ContentState = { trains: [{ at: s(NOW) - 10, cancelled: false }, { at: s(NOW) + 240, cancelled: false }], updated: s(NOW), live: true };
  assert.equal(staleDate(state, NOW), s(NOW) + 20, "a train that still shows as Due counts");
  assert.equal(staleDate({ ...state, trains: state.trains.slice(1) }, NOW), s(NOW) + 120);
  assert.equal(staleDate({ ...state, trains: [] }, NOW), s(NOW) + 600);
  const aps = updatePush(state, 5, NOW).payload.aps as Record<string, unknown>;
  assert.equal(aps["stale-date"], s(NOW) + 20);
  assert.deepEqual(Object.keys(aps).sort(), ["content-state", "event", "stale-date", "timestamp"]);
});

test("notices say the trouble in a few words", () => {
  assert.equal(shortNotice("Central line: severe delays", "Central line"), "Severe delays");
  assert.equal(shortNotice("Bank closed (Northern line)", "Northern line"), "Bank closed (Northern line)");
  assert.equal(shortNotice(`Central line: ${"very ".repeat(20)}late`, "Central line").length, 40);
});

test("trouble on the way is placed on the ride, with why", () => {
  const map = parseLineMap("central", fixture("tfl-sequence-central.json"))!;
  const ride = withStations(contract().attributes.follow, map);
  const issue = (detail: string): Issue => ({ signature: "x", severity: "delays", line: "Central line", title: "Central line: severe delays", detail });
  // Redbridge to Liverpool Street is eight stations; Leytonstone is the third.
  assert.equal(ride.stations.length, 8);
  assert.deepEqual(troubleFor(issue("Severe delays between Leytonstone and Liverpool Street due to a signal failure at Leytonstone."), ride, map), contract()["content-state"].trouble);
  // A stretch that only reaches the first stations of yours, or the other way round as TfL wrote it.
  assert.deepEqual(troubleFor(issue("Severe delays between Hainault and Leytonstone."), ride, map).span, [0, 0.29]);
  // Of several stretches a notice names, the one your ride is on, with every place it could end.
  assert.deepEqual(troubleFor(issue("Severe delays between North Acton and Ealing Broadway / West Ruislip and between, Leytonstone and Epping / Hainault via Newbury Park."), ride, map),
    { severity: "delays", from: "Leytonstone", to: "Epping / Hainault", span: [0, 0.29] });
  // No stretch named, or one that isn't on the line: the whole ride, so no span.
  assert.deepEqual(troubleFor(issue("Severe delays due to a faulty train."), ride, map), { severity: "delays", cause: "Faulty train" });
  assert.deepEqual(troubleFor(issue("Severe delays between Narnia and Leytonstone."), ride, map), { severity: "delays", from: "Narnia", to: "Leytonstone" });
  assert.deepEqual(troubleFor(issue("Severe delays between Leytonstone and Liverpool Street."), ride, undefined), { severity: "delays", from: "Leytonstone", to: "Liverpool Street" });
  // News of where it is, with the same few words, is still news.
  const shown: ContentState = { trains: [], notice: "Severe delays", trouble: { severity: "delays", span: [0, 0.5] }, updated: s(NOW), live: true };
  assert.equal(urgency(shown, { ...shown, trouble: { severity: "delays", span: [0, 1] } }, NOW), 5);
  assert.equal(urgency(shown, { ...shown, updated: s(NOW) + 60 }, NOW + 60_000), 0);
});

test("a saved line starts one when its time begins, once, and not in its last ten minutes", () => {
  const device = { token: "ab".repeat(32), environment: "sandbox" as const, time_zone: "Europe/London", alerts: JSON.stringify([commute]), start_token: "ef".repeat(40), started: "{}", state: "{}" };
  const [due] = dueStarts([device], NOW);
  assert.equal(due.alert.id, "commute");
  assert.equal(due.follow.from!.name, "Redbridge");
  assert.equal(due.ends, Date.parse("2026-11-25T20:00:00Z"));
  assert.deepEqual(dueStarts([{ ...device, started: JSON.stringify({ [due.occurrence]: due.ends }) }], NOW), [], "already started this time");
  assert.deepEqual(dueStarts([{ ...device, state: JSON.stringify({ revoked: NOW - 60_000 }) }], NOW), [], "not for a phone whose invitation was taken out");

  // Two times that overlap: each starts once, not one after the other every minute.
  const overlapping = { ...device, alerts: JSON.stringify([{ ...commute, windows: [{ start: 18 * 60 + 30, end: 20 * 60 }, { start: 19 * 60, end: 20 * 60 + 30 }] }]) };
  const first = dueStarts([overlapping], NOW)[0];
  const second = dueStarts([{ ...overlapping, started: JSON.stringify({ [first.occurrence]: first.ends }) }], NOW)[0];
  assert.notEqual(second.occurrence, first.occurrence);
  assert.deepEqual(dueStarts([{ ...overlapping, started: JSON.stringify({ [first.occurrence]: first.ends, [second.occurrence]: second.ends }) }], NOW), []);
  assert.deepEqual(dueStarts([device], Date.parse("2026-11-25T19:51:00Z")), [], "nine minutes left");
  assert.deepEqual(dueStarts([{ ...device, alerts: JSON.stringify([{ ...commute, liveActivity: false }]) }], NOW), []);
  assert.deepEqual(dueStarts([device], Date.parse("2026-11-28T19:15:00Z")), [], "not on a Saturday");
});

// MARK: The server

const activity = "12".repeat(40), startToken = "ef".repeat(40), phone = "ab".repeat(32);
const mine = "a".repeat(40), theirs = "b".repeat(40);

async function setup() {
  const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign"])) as CryptoKeyPair;
  const key = Buffer.from(await crypto.subtle.exportKey("pkcs8", pair.privateKey)).toString("base64");
  const db = sqliteD1();
  const env = {
    DB: db, APP_TOKEN: "app-token", APNS_KEY: key, APNS_KEY_ID: "KEY123", APNS_TEAM_ID: "TEAM123456", APNS_TOPIC: "com.cloudslope.beeline",
    STATUS_LIMITER: { limit: async () => ({ success: true }) },
  } as unknown as Env;
  const pushes: { url: string; headers: Record<string, string>; body: any }[] = [];
  const apns = { status: 200, reason: "" };
  /** Channel requests: made, and taken away. */
  const channels: { method: string; url: string; headers: Record<string, string> }[] = [];
  const broadcast = { status: 201, reason: "" };
  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = String(input instanceof Request ? input.url : input);
    if (url.includes("api-manage-broadcast")) {
      channels.push({ method: init!.method!, url, headers: init!.headers as Record<string, string> });
      if (init!.method === "DELETE") return new Response(null, { status: 204 });
      return broadcast.status === 201
        ? new Response(null, { status: 201, headers: { "apns-channel-id": `Y2hhbm5lbA${channels.length}==` } })
        : new Response(JSON.stringify({ reason: broadcast.reason }), { status: broadcast.status });
    }
    if (url.includes("push.apple.com")) {
      pushes.push({ url, headers: init!.headers as Record<string, string>, body: JSON.parse(init!.body as string) });
      return new Response(apns.status === 200 ? "" : JSON.stringify({ reason: apns.reason }), { status: apns.status });
    }
    if (url.includes("/Line/Mode/")) return Response.json(fixture("tfl-lines.json"));
    if (url.includes("/Route/Sequence/")) return Response.json(fixture(url.includes("/central/") ? "tfl-sequence-central.json" : "tfl-sequence-elizabeth.json"));
    if (url.includes("/Arrivals/")) return Response.json(fixture("tfl-arrivals-central.json"));
    if (url.includes("/ArrivalDepartures")) return Response.json(fixture("tfl-departures-elizabeth.json"));
    if (url.includes("/StopPoint/Mode/")) return Response.json([]);
    if (url.includes("/Status")) return Response.json([{ id: "central", name: "Central", lineStatuses: [{ statusSeverity: 10, statusSeverityDescription: "Good Service" }] }]);
    throw new Error(`unexpected fetch ${url}`);
  }) as typeof fetch;
  const call = (method: string, path: string, secret?: string, body?: unknown) => {
    const headers: Record<string, string> = { authorization: "Bearer app-token", "content-type": "application/json" };
    if (secret) headers["x-device-secret"] = secret;
    return worker.fetch(new Request(`https://alerts.example.com${path}`, { method, headers, body: body ? JSON.stringify(body) : undefined }), env, {} as ExecutionContext);
  };
  const rows = (sql: string, ...args: unknown[]) => (db.prepare(sql).bind(...args).all() as Promise<{ results: any[] }>).then((r) => r.results);
  return { env, db, pushes, apns, channels, broadcast, call, rows };
}

const follow = contract().attributes.follow;

test("a phone registers its Live Activity and gets the next trains back at once", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: NOW });
  const { call, rows } = await setup();
  const ends = s(NOW) + 3600;
  const reply = await call("PUT", `/v1/activities/${activity}`, mine, { environment: "sandbox", follow, ends });
  assert.equal(reply.status, 200);
  const { state, pushes: canPush } = (await reply.json()) as { state: ContentState; pushes: boolean };
  assert.deepEqual(state.trains.map((t) => t.at), [1795634274, 1795634664]);
  assert.equal(state.live, true);
  assert.equal(canPush, true, "the phone needn't keep it fresh itself");
  const [row] = await rows("SELECT * FROM activities");
  assert.equal(row.ends_at, ends * 1000);
  assert.deepEqual(JSON.parse(row.state), state, "kept, so the next minute pushes only news");

  assert.equal((await call("PUT", `/v1/activities/${activity}`, theirs, { environment: "sandbox", follow, ends })).status, 403);
  assert.equal((await call("DELETE", `/v1/activities/${activity}`, theirs)).status, 200);
  assert.equal((await rows("SELECT token FROM activities")).length, 1, "only its owner removes it");
  assert.equal((await call("DELETE", `/v1/activities/${activity}`, mine)).status, 200);
  assert.equal((await rows("SELECT token FROM activities")).length, 0);
});

test("only lines TfL has live times for, ends ahead, and four at a time per invitation", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: NOW });
  const { call, rows } = await setup();
  const ends = s(NOW) + 3600;
  const rail = { ...follow, line: { id: "c2c", name: "c2c" }, mode: "national-rail" };
  assert.equal((await call("PUT", `/v1/activities/${activity}`, mine, { environment: "sandbox", follow: rail, ends })).status, 400);
  assert.equal((await call("PUT", `/v1/activities/${activity}`, mine, { environment: "sandbox", follow, ends: s(NOW) - 1 })).status, 400);
  assert.equal((await call("PUT", `/v1/activities/${activity}`, mine, { environment: "sandbox", follow: { ...follow, to: undefined }, ends })).status, 400);
  for (let i = 0; i < 5; i++) {
    t.mock.timers.setTime(NOW + i * 1000);
    assert.equal((await call("PUT", `/v1/activities/${String(i).repeat(80)}`, mine, { environment: "sandbox", follow, ends })).status, 200);
  }
  assert.deepEqual((await rows("SELECT token FROM activities ORDER BY token")).map((r) => r.token[0]), ["1", "2", "3", "4"], "the oldest made room");
});

test("every minute: news is pushed to the Live Activity, sameness isn't, and it ends on time", async () => {
  const { env, db, pushes, rows } = await setup();
  const ends = NOW + 30 * 60_000;
  await db.prepare("INSERT INTO activities (token, environment, follow, ends_at, state, updated_at, secret_hash, enrollment_hash) VALUES (?1, 'sandbox', ?2, ?3, '', ?4, 'h', 'e')")
    .bind(activity, JSON.stringify(follow), ends, NOW).run();

  assert.deepEqual(await runActivities(env, NOW), { followed: 1, sent: 1, started: 0, ended: 0 });
  const [push] = pushes;
  assert.equal(push.url, `https://api.sandbox.push.apple.com/3/device/${activity}`);
  assert.equal(push.headers["apns-topic"], "com.cloudslope.beeline.push-type.liveactivity");
  assert.equal(push.headers["apns-push-type"], "liveactivity");
  assert.equal(push.headers["apns-priority"], "10");
  assert.equal(push.body.aps.event, "update");
  assert.deepEqual(push.body.aps["content-state"].trains.map((t: { at: number }) => t.at), [1795634274, 1795634664]);
  assert.equal(push.body.aps["stale-date"], s(NOW) + 120);

  pushes.length = 0;
  assert.deepEqual(await runActivities(env, NOW + 30_000), { followed: 1, sent: 0, started: 0, ended: 0 }, "nothing new");
  assert.equal(pushes.length, 0);
  assert.deepEqual(await runActivities(env, NOW + 60_000), { followed: 1, sent: 1, started: 0, ended: 0 }, "a minute on, for the minutes to each");
  assert.equal(pushes[0].headers["apns-priority"], "5", "not counted against the budget");
  pushes.length = 0;

  assert.deepEqual(await runActivities(env, NOW + 3 * 60_000), { followed: 1, sent: 1, started: 0, ended: 0 }, "the 19:17 has gone");
  assert.deepEqual(pushes[0].body.aps["content-state"].trains.map((t: { at: number }) => t.at), [1795634664]);

  pushes.length = 0;
  assert.deepEqual(await runActivities(env, ends), { followed: 0, sent: 0, started: 0, ended: 1 });
  assert.equal(pushes[0].body.aps.event, "end");
  assert.equal((await rows("SELECT token FROM activities")).length, 0);
});

test("a Live Activity the phone has dismissed is forgotten", async () => {
  const { env, db, apns, rows } = await setup();
  await db.prepare("INSERT INTO activities (token, environment, follow, ends_at, state, updated_at, secret_hash, enrollment_hash) VALUES (?1, 'sandbox', ?2, ?3, '', ?4, 'h', 'e')")
    .bind(activity, JSON.stringify(follow), NOW + 30 * 60_000, NOW).run();
  Object.assign(apns, { status: 410, reason: "Unregistered" });
  await runActivities(env, NOW);
  assert.equal((await rows("SELECT token FROM activities")).length, 0);
});

test("at a saved line's travel time the server starts the Live Activity on a channel of its own, once, and keeps it up to date", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: NOW });
  const { env, db, pushes, channels, call, rows } = await setup();
  const registration = { environment: "sandbox", timeZone: "Europe/London", alerts: [commute], startToken };
  const reply = await call("PUT", `/v1/devices/${phone}`, mine, registration);
  assert.equal(reply.status, 200, await reply.clone().text());
  assert.equal(db.rows.get(phone)!.start_token, startToken);

  assert.deepEqual(await runActivities(env, NOW), { followed: 0, sent: 0, started: 1, ended: 0 });
  assert.equal(channels[0].method, "POST");
  assert.equal(channels[0].url, "https://api-manage-broadcast.sandbox.push.apple.com:2195/1/apps/com.cloudslope.beeline/channels");
  const [push] = pushes;
  assert.equal(push.url, `https://api.sandbox.push.apple.com/3/device/${startToken}`);
  assert.equal(push.headers["apns-topic"], "com.cloudslope.beeline.push-type.liveactivity");
  assert.equal(push.body.aps.event, "start");
  assert.equal(push.body.aps["input-push-channel"], "Y2hhbm5lbA1==");
  assert.equal(push.body.aps.attributes.key, "alert:commute");
  assert.match(push.body.aps.attributes.ref, /^[0-9a-f]{64}$/);
  assert.equal(push.body.aps.attributes.ends, s(Date.parse("2026-11-25T20:00:00Z")));
  assert.deepEqual(push.body.aps["content-state"].trains.map((t: { to?: string; platform?: string }) => [t.to, t.platform]),
    [["West Ruislip", "1"], ["Ealing Broadway", "1"]], "where each is going, and from which platform");
  const [row] = await rows("SELECT token, channel, ends_at FROM activities");
  assert.deepEqual({ ...row }, { token: push.body.aps.attributes.ref, channel: "Y2hhbm5lbA1==", ends_at: Date.parse("2026-11-25T20:00:00Z") });

  // Kept up to date from the next minute, with nothing from the phone.
  pushes.length = 0;
  assert.deepEqual(await runActivities(env, NOW + 60_000), { followed: 1, sent: 1, started: 0, ended: 0 }, "not started again this evening");
  assert.equal(pushes[0].url, "https://api.sandbox.push.apple.com/4/broadcasts/apps/com.cloudslope.beeline");
  assert.equal(pushes[0].headers["apns-channel-id"], "Y2hhbm5lbA1==");
  assert.equal(pushes[0].headers["apns-push-type"], "liveactivity");
  assert.equal(pushes[0].body.aps.event, "update");
  assert.deepEqual(JSON.parse((await rows("SELECT started FROM devices"))[0].started), { [`commute@${Date.parse("2026-11-25T19:00:00Z")}`]: Date.parse("2026-11-25T20:00:00Z") });

  // Dismissed on the phone: only its own install can say so, and it ends at the next run, channel and all.
  assert.equal((await call("DELETE", `/v1/activities/${row.token}`, theirs)).status, 200);
  assert.equal((await rows("SELECT ends_at FROM activities"))[0].ends_at, Date.parse("2026-11-25T20:00:00Z"));
  t.mock.timers.setTime(NOW + 90_000);
  assert.equal((await call("DELETE", `/v1/activities/${row.token}`, mine)).status, 200);
  pushes.length = 0;
  assert.deepEqual(await runActivities(env, NOW + 2 * 60_000), { followed: 0, sent: 0, started: 0, ended: 1 });
  assert.equal(pushes[0].body.aps.event, "end");
  // The channel stays an hour, so a phone in a tunnel at the end still gets it; then it goes.
  assert.equal(channels.length, 1);
  await runActivities(env, NOW + 30 * 60_000);
  assert.equal(channels.length, 1, "not yet");
  assert.equal(pushes.length, 1, "the end goes once");
  await runActivities(env, NOW + 63 * 60_000);
  assert.deepEqual(channels.map((c) => [c.method, c.headers["apns-channel-id"]]), [["POST", undefined], ["DELETE", "Y2hhbm5lbA1=="]]);
  assert.equal((await rows("SELECT token FROM activities")).length, 0);

  // A registration without the token (notifications reset) stops the starts.
  await call("PUT", `/v1/devices/${phone}`, mine, { ...registration, startToken: undefined });
  assert.equal(db.rows.get(phone)!.start_token, null);
});

test("without the Broadcast capability a start asks the phone for a token, as before, and channels aren't asked for again soon", async () => {
  const { env, db, pushes, channels, broadcast, call, rows } = await setup();
  Object.assign(broadcast, { status: 400, reason: "FeatureNotEnabled" });
  const alerts = [commute, { ...commute, id: "other" }];
  assert.equal((await call("PUT", `/v1/devices/${phone}`, mine, { environment: "sandbox", timeZone: "Europe/London", alerts, startToken })).status, 200);
  assert.deepEqual(await runActivities(env, NOW), { followed: 0, sent: 0, started: 2, ended: 0 });
  assert.equal(channels.length, 1, "asked once");
  assert.deepEqual(pushes.map((p) => [p.body.aps["input-push-token"], p.body.aps["input-push-channel"], p.body.aps.attributes.ref]), [[1, undefined, undefined], [1, undefined, undefined]]);
  assert.equal((await rows("SELECT token FROM activities")).length, 0, "the phone registers it with its token");
  assert.ok(await db.prepare("SELECT 1 FROM meta WHERE key = 'no_channels:sandbox'").first());
});

test("one run at a time, and trouble TfL didn't say this time keeps its notice", async () => {
  const { env, db, pushes } = await setup();
  const shown: ContentState = { trains: [{ at: 1795634274, cancelled: false }, { at: 1795634664, cancelled: false }], notice: "Severe delays", updated: s(NOW), live: true };
  await db.prepare("INSERT INTO activities (token, environment, follow, ends_at, state, updated_at, secret_hash, enrollment_hash) VALUES (?1, 'sandbox', ?2, ?3, ?4, ?5, 'h', 'e')")
    .bind(activity, JSON.stringify(follow), NOW + 30 * 60_000, JSON.stringify(shown), NOW).run();

  await db.prepare("INSERT INTO meta (key, value, updated_at) VALUES ('live_run', '', ?1)").bind(Date.now()).run();
  assert.deepEqual(await runActivities(env, NOW), { followed: 0, sent: 0, started: 0, ended: 0 }, "another run has the turn");
  await db.prepare("UPDATE meta SET updated_at = 0 WHERE key = 'live_run'").run();

  // TfL's status doesn't answer: the trains are the same, and the notice stays, so nothing to push.
  const fetchWithStatus = globalThis.fetch;
  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) =>
    String(input).includes("/Status") ? new Response("", { status: 503 }) : fetchWithStatus(input, init)) as typeof fetch;
  assert.deepEqual(await runActivities(env, NOW), { followed: 1, sent: 0, started: 0, ended: 0 });
  assert.equal(pushes.length, 0);

  // It answers good service: the notice goes.
  globalThis.fetch = fetchWithStatus;
  assert.deepEqual(await runActivities(env, NOW), { followed: 1, sent: 1, started: 0, ended: 0 });
  assert.equal(pushes[0].body.aps["content-state"].notice, undefined);
});

test("one set to start at the station waits for the phone to get there, during its times, once a time", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: NOW });
  const { env, pushes, channels, call, rows } = await setup();
  const atStation: Alert = { ...commute, startsAtStation: true };
  const registration = { environment: "sandbox", timeZone: "Europe/London", alerts: [atStation], startToken };
  assert.equal((await call("PUT", `/v1/devices/${phone}`, mine, registration)).status, 200);
  assert.deepEqual(await runActivities(env, NOW), { followed: 0, sent: 0, started: 0, ended: 0 }, "not at 19:00 by itself");

  // Got to Redbridge at 19:15: on now, until the time ends at 20:00, or 45 minutes on if that's later.
  const reply = await call("POST", `/v1/devices/${phone}/presence`, mine, { station: "940GZZLURBG", here: true });
  assert.equal(reply.status, 200, await reply.clone().text());
  assert.deepEqual(await reply.json(), { ok: true, started: 1 });
  assert.equal(pushes[0].body.aps.event, "start");
  assert.equal(pushes[0].body.aps.attributes.stop, "Redbridge");
  assert.equal(pushes[0].body.aps["input-push-channel"], "Y2hhbm5lbA1==");
  assert.deepEqual((await rows("SELECT device, alert, ends_at FROM activities")).map((r) => ({ ...r })),
    [{ device: phone, alert: "commute", ends_at: NOW + 45 * 60_000 }]);

  // Through the barriers and back out again: not a second time.
  assert.deepEqual(await (await call("POST", `/v1/devices/${phone}/presence`, mine, { station: "940GZZLURBG", here: true })).json(), { ok: true, started: 0 });
  assert.equal(pushes.length, 1);
  assert.equal((await call("POST", `/v1/devices/${phone}/presence`, theirs, { station: "940GZZLURBG", here: true })).status, 403, "only its own install says");
  assert.deepEqual(await (await call("POST", `/v1/devices/${phone}/presence`, mine, { station: "940GZZLUBNK", here: true })).json(), { ok: true, started: 0 }, "not a station it boards at");

  // Outside its times, getting to the station starts nothing.
  t.mock.timers.setTime(Date.parse("2026-11-25T21:00:00Z"));
  assert.deepEqual(await (await call("POST", `/v1/devices/${phone}/presence`, mine, { station: "940GZZLURBG", here: true })).json(), { ok: true, started: 0 });
  assert.equal(channels.filter((c) => c.method === "POST").length, 1);
  assert.equal((await call("POST", `/v1/devices/${phone}/activities`, mine, { alert: "commute" })).status, 409);
});

test("already at the station when its time begins: it starts then, and not once you've left", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: Date.parse("2026-11-25T18:50:00Z") });
  const { env, pushes, call } = await setup();
  const atStation: Alert = { ...commute, startsAtStation: true };
  assert.equal((await call("PUT", `/v1/devices/${phone}`, mine, { environment: "sandbox", timeZone: "Europe/London", alerts: [atStation], startToken })).status, 200);
  // At Redbridge from 18:50, ten minutes before the time.
  assert.deepEqual(await (await call("POST", `/v1/devices/${phone}/presence`, mine, { station: "940GZZLURBG", here: true })).json(), { ok: true, started: 0 });
  assert.deepEqual(await runActivities(env, Date.parse("2026-11-25T18:59:00Z")), { followed: 0, sent: 0, started: 0, ended: 0 });
  assert.deepEqual(await runActivities(env, Date.parse("2026-11-25T19:00:30Z")), { followed: 0, sent: 0, started: 1, ended: 0 }, "the time begins with you there");
  assert.equal(pushes[0].body.aps.attributes.stop, "Redbridge");

  // Another day: left before the time began.
  const device = { token: phone, environment: "sandbox" as const, time_zone: "Europe/London", alerts: JSON.stringify([atStation]), start_token: startToken, started: "{}", state: "{}" };
  const at = (id: string, since: number) => JSON.stringify({ id, since });
  const seven = Date.parse("2026-11-26T19:00:30Z");
  assert.equal(dueStarts([{ ...device, at_station: at("940GZZLURBG", seven - 60_000) }], seven).length, 1);
  assert.equal(dueStarts([{ ...device, at_station: null }], seven).length, 0, "left");
  assert.equal(dueStarts([{ ...device, at_station: at("940GZZLUBNK", seven - 60_000) }], seven).length, 0, "somewhere else");
  assert.equal(dueStarts([{ ...device, at_station: at("940GZZLURBG", seven - 17 * 3600_000) }], seven).length, 0, "said too long ago");
  await call("POST", `/v1/devices/${phone}/presence`, mine, { station: "940GZZLURBG", here: false });
});

test("a Shortcut starts one whenever it's run, the way asked, in place of the one showing", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: Date.parse("2026-11-25T21:00:00Z") });
  const { pushes, call, rows } = await setup();
  assert.equal((await call("PUT", `/v1/devices/${phone}`, mine, { environment: "sandbox", timeZone: "Europe/London", alerts: [commute], startToken })).status, 200);
  const first = await call("POST", `/v1/devices/${phone}/activities`, mine, { alert: "commute", way: "back", anyTime: true });
  assert.equal(first.status, 200, await first.clone().text());
  assert.equal(pushes[0].body.aps.attributes.stop, "Paddington", "coming back boards the last stretch the other way");
  assert.equal(pushes[0].body.aps.attributes.ends, s(Date.parse("2026-11-25T22:30:00Z")), "90 minutes, outside its times");

  t.mock.timers.setTime(Date.parse("2026-11-25T21:01:00Z"));
  assert.equal((await call("POST", `/v1/devices/${phone}/activities`, mine, { alert: "commute", anyTime: true })).status, 200);
  assert.equal(pushes[1].body.aps.attributes.stop, "Redbridge", "out unless asked");
  const showing = await rows("SELECT ends_at FROM activities ORDER BY ends_at");
  assert.deepEqual(showing.map((r) => r.ends_at), [Date.parse("2026-11-25T21:01:00Z"), Date.parse("2026-11-25T22:31:00Z")], "the first ends at the next run");

  // A saved line not set to start at the station can't be started that way.
  assert.equal((await call("POST", `/v1/devices/${phone}/activities`, mine, { alert: "commute" })).status, 409);
});

test("starting at the station is only kept for one that shows its trains", () => {
  const [kept] = validAlerts([{ ...commute, startsAtStation: true }]);
  assert.equal(kept.startsAtStation, true);
  const [dropped] = validAlerts([{ ...commute, liveActivity: false, startsAtStation: true }]);
  assert.equal(dropped.startsAtStation, undefined);
});

test("each time says how its trains come on: at the time, at the station, or not at all", async (t) => {
  // Mornings back at 07:30 start at the time; evenings out at 19:00 start at Redbridge.
  const mixed: Alert = {
    ...commute, liveActivity: undefined,
    windows: [{ start: 19 * 60, end: 20 * 60, lockScreen: "station" }, { start: 7 * 60 + 30, end: 9 * 60 + 30, direction: "back", lockScreen: "time" }],
  };
  const device = { token: phone, environment: "sandbox" as const, time_zone: "Europe/London", alerts: JSON.stringify([mixed]), start_token: startToken, started: "{}", state: "{}" };
  const morning = Date.parse("2026-11-26T07:30:30Z"), evening = Date.parse("2026-11-25T19:00:30Z");
  assert.equal(dueStarts([device], morning)[0]?.follow.from?.name, "Paddington", "the morning starts at its time");
  assert.deepEqual(dueStarts([device], evening), [], "the evening waits for the station");
  assert.equal(dueStarts([{ ...device, at_station: JSON.stringify({ id: "940GZZLURBG", since: evening - 60_000 }) }], evening).length, 1);
  const off = { ...mixed, windows: [{ ...mixed.windows[1], lockScreen: "off" as const }] };
  assert.deepEqual(dueStarts([{ ...device, alerts: JSON.stringify([off]) }], morning), [], "off is off");

  t.mock.timers.enable({ apis: ["Date"], now: evening + 60_000 });
  const { pushes, call } = await setup();
  assert.equal((await call("PUT", `/v1/devices/${phone}`, mine, { environment: "sandbox", timeZone: "Europe/London", alerts: [mixed], startToken })).status, 200);
  assert.deepEqual(await (await call("POST", `/v1/devices/${phone}/presence`, mine, { station: "940GZZLURBG", here: true })).json(), { ok: true, started: 1 });
  assert.equal(pushes[0].body.aps.attributes.stop, "Redbridge");

  // What the server keeps of each time's choice, and of a word it doesn't know.
  const [kept] = validAlerts([{ ...mixed, windows: [...mixed.windows, { start: 600, end: 660, lockScreen: "sometimes" }] }]);
  assert.deepEqual(kept.windows.map((w) => w.lockScreen), ["station", "time", "off"]);
});

test("an active saved card follows edits to its direction's destination and clearing the filter", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: NOW });
  const { call, env, pushes } = await setup();
  const save = async (destination?: string) => {
    const segments = commute.segments.map((s, i) => i === 0 ? { ...s, destination } : s);
    const response = await call("PUT", `/v1/devices/${phone}`, mine, { environment: "sandbox", timeZone: "Europe/London", alerts: [{ ...commute, segments }], startToken });
    assert.equal(response.status, 200);
  };
  await save();
  await runActivities(env, NOW);
  assert.ok(pushes[0].body.aps["content-state"].trains.length);
  t.mock.timers.setTime(NOW + 60_000);
  await save("Epping");
  await runActivities(env, NOW + 60_000);
  assert.deepEqual(pushes.at(-1)!.body.aps["content-state"].trains, []);
  t.mock.timers.setTime(NOW + 120_000);
  await save();
  await runActivities(env, NOW + 120_000);
  assert.ok(pushes.at(-1)!.body.aps["content-state"].trains.length);
});
