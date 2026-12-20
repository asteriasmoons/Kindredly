import { randomBytes, randomUUID } from "node:crypto";
import { fileURLToPath } from "node:url";
import { setTimeout as delay } from "node:timers/promises";
import express from "express";
import { createRemoteJWKSet, jwtVerify } from "jose";
import { AccessToken, RoomServiceClient, TrackSource } from "livekit-server-sdk";

function requireSetting(name) {
    const value = process.env[name];
    if (!value) throw new Error(`Missing setting ${name}`);
    return value;
}

function secureURL(name, scheme) {
    const url = new URL(requireSetting(name));
    if (url.protocol !== scheme || url.username || url.password) throw new Error(`Invalid setting ${name}`);
    return url;
}

const origin = secureURL("KINDREDLY_AUDIO_ORIGIN", "https:").origin;
const service = secureURL("KINDREDLY_AUDIO_AUTHORIZATION_URL", "https:");
const serviceToken = requireSetting("KINDREDLY_AUDIO_AUTHORIZATION_TOKEN");
const server = secureURL("LIVEKIT_WS_URL", "wss:");
const livekitHTTP = new URL(server);
livekitHTTP.protocol = "https:";
const livekitKey = requireSetting("LIVEKIT_API_KEY");
const livekitSecret = requireSetting("LIVEKIT_API_SECRET");
const appleAudience = process.env.KINDREDLY_APPLE_AUDIENCE || "im.lystaria.Kindredly";
const livekit = new RoomServiceClient(livekitHTTP.href, livekitKey, livekitSecret);
const appleKeys = createRemoteJWKSet(new URL("https://appleid.apple.com/auth/keys"));
const listenPort = Number(process.env.PORT || 8090);
const identifier = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
const opaque = /^[A-Za-z0-9_-]{16,128}$/;
const roomRoot = "/kindredly/audio-room";
const apiRoot = "/kindredly/api/audio";
const participantLimit = 70;
const roomLimit = 200;
const ttl = { challenge: 180_000, admission: 30_000, session: 3_600_000 };
const challenges = new Map();
const admissions = new Map();
const sessions = new Map();
const rooms = new Map();
const limits = new Map();
const app = express();

class RequestError extends Error {
    constructor(status) {
        super("Audio request rejected");
        this.status = status;
    }
}

function randomToken() {
    return randomBytes(32).toString("base64url");
}

function put(store, value, duration) {
    if (store.size >= 5000) throw new RequestError(503);
    const key = randomToken();
    store.set(key, { value, until: Date.now() + duration });
    return key;
}

function take(store, key, consume = false) {
    if (typeof key !== "string" || !opaque.test(key)) throw new RequestError(401);
    const entry = store.get(key);
    if (!entry || entry.until <= Date.now()) throw new RequestError(401);
    if (consume) store.delete(key);
    return entry.value;
}

function scope(input) {
    if (![input?.community, input?.channel].every(value => typeof value === "string" && identifier.test(value))) {
        throw new RequestError(400);
    }
    return { community: input.community.toLowerCase(), channel: input.channel.toLowerCase() };
}

function sameScope(first, second) {
    return first.community === second.community && first.channel === second.channel;
}

function rate(key, count, duration) {
    const now = Date.now();
    const previous = limits.get(key);
    if (!previous || previous.until <= now) {
        if (limits.size >= 10_000) throw new RequestError(503);
        limits.set(key, { count: 1, until: now + duration });
    } else if (++previous.count > count) {
        throw new RequestError(429);
    }
}

async function authorization(subject, resource) {
    const response = await fetch(service, {
        method: "POST",
        redirect: "error",
        signal: AbortSignal.timeout(5000),
        headers: { Authorization: `Bearer ${serviceToken}`, "Content-Type": "application/json" },
        body: JSON.stringify({ subject, ...resource })
    });
    if (response.status === 403 || response.status === 404) throw new RequestError(403);
    if (!response.ok) throw new RequestError(503);
    const access = await response.json();
    if (access.connect !== true || !["voice", "stage"].includes(access.kind) ||
        typeof access.identity !== "string" || !identifier.test(access.identity) ||
        typeof access.name !== "string" || !access.name.trim()) {
        throw new RequestError(403);
    }
    return {
        identity: access.identity.toLowerCase(),
        name: access.name.trim().slice(0, 80),
        kind: access.kind,
        speak: access.speak === true,
        manage: access.moderate === true
    };
}

function currentSession(request) {
    if (request.get("origin") !== origin || request.get("X-Kindredly-Request") !== "room-v1") throw new RequestError(403);
    const cookie = request.get("cookie")?.split(";").map(part => part.trim())
        .find(part => part.startsWith("__Host-kindredly_audio="))?.slice("__Host-kindredly_audio=".length);
    const session = take(sessions, cookie);
    if (!sameScope(session.resource, scope(request.body))) throw new RequestError(403);
    rate(cookie, 40, 60_000);
    return session;
}

function roomKey(resource) {
    return `${resource.community}:${resource.channel}`;
}

function getRoom(resource, access) {
    const key = roomKey(resource);
    let room = rooms.get(key);
    if (!room) {
        if (rooms.size >= roomLimit) throw new RequestError(503);
        room = {
            resource, kind: access.kind, name: `kindredly-${randomUUID()}`,
            ended: false, members: new Map(), requests: new Map(), speakers: new Set(),
            operations: Promise.resolve(), touched: Date.now()
        };
        rooms.set(key, room);
    }
    return room;
}

function serialize(room, action) {
    const operation = room.operations.then(action);
    room.operations = operation.catch(() => {});
    return operation;
}

function stageState(room, access, session) {
    return {
        ended: room.ended || session.generation !== room.name,
        canManage: room.kind === "stage" && access.manage,
        requested: room.requests.has(access.identity),
        requests: room.kind === "stage" && access.manage ? [...room.requests.values()] : []
    };
}

function publishingAllowed(room, access) {
    return access.speak && (room.kind === "voice" || access.manage || room.speakers.has(access.identity));
}

function permissions(canPublish) {
    return {
        canPublish,
        canSubscribe: true,
        canPublishData: false,
        canUpdateMetadata: false,
        canPublishSources: [TrackSource.MICROPHONE]
    };
}

app.disable("x-powered-by");
app.set("trust proxy", "loopback");
app.use(express.json({ limit: "12kb" }));
app.use((request, response, next) => {
    response.set({
        "Cache-Control": "no-store",
        "Referrer-Policy": "no-referrer",
        "X-Content-Type-Options": "nosniff",
        "Content-Security-Policy":
            `default-src 'none'; script-src 'self'; connect-src 'self' ${server.origin} ${livekitHTTP.origin}; media-src 'self' blob:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'`
    });
    next();
});

app.post(`${apiRoot}/challenge`, (request, response) => {
    rate(`challenge:${request.ip}`, 30, 60_000);
    const resource = scope(request.body);
    const nonce = randomToken();
    response.json({ id: put(challenges, { resource, nonce }, ttl.challenge), nonce });
});

app.post(`${apiRoot}/authorize`, async (request, response) => {
    rate(`authorize:${request.ip}`, 30, 60_000);
    const resource = scope(request.body);
    const attempt = take(challenges, request.body.challenge, true);
    if (!sameScope(attempt.resource, resource) || typeof request.body.identityToken !== "string") throw new RequestError(401);
    let claims;
    try {
        ({ payload: claims } = await jwtVerify(request.body.identityToken, appleKeys, {
            issuer: "https://appleid.apple.com",
            audience: appleAudience,
            algorithms: ["RS256"],
            requiredClaims: ["exp", "iat", "sub", "nonce"],
            maxTokenAge: "5m"
        }));
    } catch {
        throw new RequestError(401);
    }
    if (claims.nonce !== attempt.nonce) throw new RequestError(401);
    await authorization(claims.sub, resource);
    response.json({ code: put(admissions, { subject: claims.sub, resource }, ttl.admission) });
});

app.post(roomRoot, (request, response) => {
    const launch = take(admissions, request.body?.admission, true);
    if (!sameScope(launch.resource, scope(request.query))) throw new RequestError(403);
    const session = put(sessions, { ...launch, generation: null }, ttl.session);
    response.cookie("__Host-kindredly_audio", session, {
        path: "/", secure: true, httpOnly: true, sameSite: "strict", maxAge: ttl.session
    });
    response.sendFile(fileURLToPath(new URL("room.html", import.meta.url)));
});

app.get("/kindredly/room.js", (_, response) => {
    response.sendFile(fileURLToPath(new URL("room.js", import.meta.url)));
});

app.get("/kindredly/vendor/livekit-client.umd.min.js", (_, response) => {
    response.sendFile(fileURLToPath(new URL("node_modules/livekit-client/dist/livekit-client.umd.min.js", import.meta.url)));
});

app.post(`${apiRoot}/join`, async (request, response) => {
    const session = currentSession(request);
    const access = await authorization(session.subject, session.resource);
    const room = getRoom(session.resource, access);
    const outcome = await serialize(room, async () => {
        if (access.kind !== room.kind || (room.kind === "stage" && room.ended && !access.manage)) throw new RequestError(403);
        if (room.ended) {
            room.name = `kindredly-${randomUUID()}`;
            room.ended = false;
        }
        if (!room.members.has(access.identity) && room.members.size >= participantLimit) throw new RequestError(409);
        room.touched = Date.now();
        session.generation = room.name;
        const canPublish = publishingAllowed(room, access);
        room.members.set(access.identity, { subject: session.subject, canPublish, seen: Date.now() });
        const token = new AccessToken(livekitKey, livekitSecret, { identity: access.identity, name: access.name, ttl: "90s" });
        token.addGrant({ room: room.name, roomJoin: true, canPublish, canSubscribe: true,
            canPublishData: false, canPublishSources: [TrackSource.MICROPHONE] });
        return {
            serverUrl: server.href,
            participantToken: await token.toJwt(),
            stage: stageState(room, access, session)
        };
    });
    response.json(outcome);
});

app.post(`${apiRoot}/:action`, async (request, response) => {
    const session = currentSession(request);
    const action = request.params.action;
    if (!["state", "request", "approve", "decline", "demote", "end"].includes(action)) throw new RequestError(404);
    const access = await authorization(session.subject, session.resource);
    const room = rooms.get(roomKey(session.resource));
    if (!room) throw new RequestError(404);
    const result = await serialize(room, async () => {
        if (access.kind !== room.kind) throw new RequestError(403);
        if (session.generation !== room.name || room.ended) return stageState(room, access, session);
        const member = room.members.get(access.identity);
        if (!member || member.subject !== session.subject) throw new RequestError(403);
        room.touched = Date.now();
        member.seen = Date.now();
        if (action === "state") return stageState(room, access, session);
        if (room.kind !== "stage") throw new RequestError(403);
        if (action === "request") {
            if (!access.speak) throw new RequestError(403);
            if (!publishingAllowed(room, access)) {
                room.requests.set(access.identity, { identity: access.identity, name: access.name, speaking: false });
            }
        } else {
            if (!access.manage) throw new RequestError(403);
            if (action === "end") {
                await livekit.deleteRoom(room.name);
                room.ended = true;
                room.members.clear();
                room.requests.clear();
                room.speakers.clear();
            } else {
                const target = request.body.participant;
                const participant = room.members.get(target);
                if (!participant || target === access.identity) throw new RequestError(403);
                if (action === "decline") {
                    room.requests.delete(target);
                } else {
                    const targetAccess = await authorization(participant.subject, room.resource);
                    if (targetAccess.identity !== target || targetAccess.kind !== room.kind || targetAccess.manage) throw new RequestError(403);
                    const promote = action === "approve";
                    if (promote && (!targetAccess.speak || !room.requests.has(target))) throw new RequestError(409);
                    await livekit.updateParticipant(room.name, target, { permission: permissions(promote) });
                    if (promote) room.speakers.add(target);
                    else room.speakers.delete(target);
                    participant.canPublish = promote;
                    room.requests.delete(target);
                }
            }
        }
        return stageState(room, access, session);
    });
    response.json(result);
});

app.use((error, request, response, next) => {
    if (response.headersSent) return next(error);
    const status = error instanceof RequestError ? error.status : error.status === 400 || error.status === 413 ? error.status : 503;
    if (status === 503) process.stderr.write("An audio dependency is unavailable.\n");
    response.status(status).json({ error: status === 503 ? "Audio service unavailable" : "Audio request rejected" });
});

async function reconcile() {
    const now = Date.now();
    for (const store of [challenges, admissions, sessions, limits]) {
        for (const [key, entry] of store) if (entry.until <= now) store.delete(key);
    }
    for (const [key, room] of rooms) {
        try {
            await serialize(room, async () => {
                if (room.ended && now - room.touched < 600_000) return;
                if (now - room.touched > 600_000) {
                    if (!room.ended && room.members.size > 0) {
                        try { await livekit.deleteRoom(room.name); }
                        catch (error) { if (error.code !== "not_found" && error.status !== 404) throw error; }
                    }
                    rooms.delete(key);
                    return;
                }
                if (room.ended || room.members.size === 0) return;
                let active;
                try {
                    active = await livekit.listParticipants(room.name);
                } catch (error) {
                    if (error.code !== "not_found" && error.status !== 404) throw error;
                    active = [];
                }
                const connected = new Set(active.map(participant => participant.identity));
                for (const [identity, member] of room.members) {
                    if (!connected.has(identity)) {
                        if (now - member.seen > 90_000) {
                            room.members.delete(identity);
                            room.requests.delete(identity);
                            room.speakers.delete(identity);
                        }
                        continue;
                    }
                    try {
                        const access = await authorization(member.subject, room.resource);
                        if (access.identity !== identity || access.kind !== room.kind) throw new RequestError(403);
                        const canPublish = publishingAllowed(room, access);
                        if (canPublish !== member.canPublish) {
                            await livekit.updateParticipant(room.name, identity, { permission: permissions(canPublish) });
                            member.canPublish = canPublish;
                        }
                    } catch (error) {
                        if (!(error instanceof RequestError) || error.status !== 403) throw error;
                        await livekit.removeParticipant(room.name, identity);
                        room.members.delete(identity);
                        room.requests.delete(identity);
                        room.speakers.delete(identity);
                    }
                }
            });
        } catch {
            process.stderr.write("An audio room could not be reconciled.\n");
        }
    }
}

async function supervise() {
    for (;;) {
        await delay(20_000);
        await reconcile();
    }
}

app.listen(listenPort, "127.0.0.1", () => {
    process.stdout.write(`Kindredly audio listening on ${listenPort}.\n`);
    supervise().catch(() => { process.stderr.write("Audio reconciliation stopped.\n"); process.exit(1); });
});
