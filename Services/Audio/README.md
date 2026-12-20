# Kindredly audio deployment

The SwiftUI voice and stage screens use LiveKit’s WebRTC browser SDK for transport in a WebKit view. This directory contains the room page and a Node broker. The broker authenticates the Apple account, requests the current membership decision from a trusted service, and issues a short-lived LiveKit token for an individual room. Preview mode keeps live audio disabled.

## Configure the broker

Install the dependencies in this directory with Node 22 or newer and run `npm start` behind an HTTPS reverse proxy. The broker binds to loopback on port 8090. Forward `/kindredly/` to that origin. Preserve the request method, request body, origin header, and both cookie headers. The trusted loopback proxy must replace client-supplied forwarding headers with the actual remote address. Choose one broker instance for a deployment. Its admission codes, connected room bookkeeping, and speaker queue are ephemeral. A scaled deployment needs shared state and coordinated reconciliation.

| Server setting | Value |
|---|---|
| `KINDREDLY_AUDIO_ORIGIN` | The public HTTPS origin that serves the broker |
| `KINDREDLY_AUDIO_AUTHORIZATION_URL` | A private authenticated HTTPS endpoint for authoritative channel access |
| `KINDREDLY_AUDIO_AUTHORIZATION_TOKEN` | Server-to-server bearer secret for the access endpoint |
| `KINDREDLY_APPLE_AUDIENCE` | Optional override for the configured Sign in with Apple app ID. Defaults to `im.lystaria.Kindredly` |
| `LIVEKIT_WS_URL` | LiveKit’s `wss://` connection URL |
| `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET` | LiveKit server credentials |
| `PORT` | Optional loopback port |

Set `KindredlyAudioRoomURL` in the app’s Info.plist to the broker’s public HTTPS origin followed by `/kindredly/audio-room`. Keep LiveKit and membership-service credentials in the server environment. The native app sends a Sign in with Apple identity token only to the broker’s same-origin HTTPS authorization endpoint. The browser session uses a single-use admission code and an HTTP-only cookie.

## Authorization endpoint

The broker posts `subject`, `community`, and `channel` to the configured authorization endpoint. The subject comes from a signature-verified Apple identity token with a broker-issued nonce. Community and channel IDs come from the app and must be looked up against authoritative records.

For an eligible participant, return a JSON object with these fields.

| Field | Meaning |
|---|---|
| `identity` | Stable UUID of the verified Kindredly account |
| `name` | Display name permitted in that room |
| `kind` | `voice` or `stage`, determined by the stored channel |
| `connect` | Current permission to join and listen |
| `speak` | Current eligibility to publish or request a speaker slot |
| `moderate` | Current permission to manage the stage |

Return HTTP 403 for denied or revoked access. Apply membership, channel overrides, rules acceptance, bans, and timeouts at this endpoint. The broker rechecks access while the room is open and removes ineligible connected participants. Stage requests and moderation actions are scoped to the broker’s live room generation. Host decisions use LiveKit’s participant permission API. The broker both restricts publication to microphone audio and issues room-only tokens with a 90-second lifetime.

Kindredly’s Supabase backend now provides this endpoint. Set `KINDREDLY_AUDIO_AUTHORIZATION_URL` to `https://<project-ref>.supabase.co/functions/v1/kindredly/audio/authorize`, and set the same random value for `KINDREDLY_AUDIO_AUTHORIZATION_TOKEN` in the broker and in the Edge Function secrets. The endpoint matches the verified Apple subject to a Kindredly account and answers from the current membership, role, ban, and timeout records. It returns 503 while the token is unset. Only accounts that use Sign in with Apple can be matched.

No broker or LiveKit project is provisioned. Voice and stage channels show that live audio isn’t configured until you deploy one.

[LiveKit client connection](https://docs.livekit.io/reference/client-sdk-js/) · [Room grants](https://docs.livekit.io/frontends/reference/tokens-grants/) · [Participant management](https://docs.livekit.io/intro/basics/rooms-participants-tracks/participants/)
