"use strict";

const statusText = document.querySelector("#status");
const activate = document.querySelector("#play");
const retry = document.querySelector("#retry");
const audio = document.querySelector("#audio");
const parameters = new URLSearchParams(location.search);
const community = parameters.get("community");
const channel = parameters.get("channel");
const roomKind = parameters.get("kind");
const validIdentifier = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
const { Room, RoomEvent, Track } = window.LivekitClient ?? {};
let currentRoom;
let roomState = {};
let stateTimer;
let leaving = false;
let deafened = false;
let needsGesture = false;

function emit(values) {
    if (values.message) statusText.textContent = values.message;
    window.webkit?.messageHandlers.kindredlyAudio.postMessage(values);
}

async function api(action, participant) {
    const response = await fetch("/kindredly/api/audio/" + action, {
        method: "POST",
        credentials: "same-origin",
        cache: "no-store",
        headers: { "Content-Type": "application/json", "X-Kindredly-Request": "room-v1" },
        body: JSON.stringify({ community, channel, participant })
    });
    if (!response.ok) {
        const message = response.status === 401 ? "Sign in to the configured audio service before joining." :
            response.status === 403 ? "The audio service denied access to this room." : "The audio service is unavailable.";
        throw new Error(message);
    }
    return response.json();
}

function participants() {
    if (!currentRoom) return [];
    return [currentRoom.localParticipant, ...currentRoom.remoteParticipants.values()].map(person => ({
        identity: person.identity,
        name: person.name || "Member",
        speaking: person.isSpeaking
    }));
}

function update() {
    const local = currentRoom?.localParticipant;
    emit({
        muted: local?.isMicrophoneEnabled !== true,
        deafened,
        canSpeak: local?.permissions?.canPublish === true,
        canManage: roomState.canManage === true,
        requested: roomState.requested === true,
        requests: roomState.requests || [],
        participants: participants()
    });
}

function disconnected() {
    clearTimeout(stateTimer);
    audio.replaceChildren();
    const message = leaving ? "You left the room." : "Audio disconnected. Rejoin to continue.";
    emit({ state: "disconnected", message, participants: [], requests: [] });
    retry.hidden = false;
    activate.hidden = true;
}

async function refreshAuthorization() {
    if (!currentRoom || leaving) return;
    const activeRoom = currentRoom;
    try {
        roomState = await api("state");
        if (currentRoom !== activeRoom || leaving) return;
        if (roomState.ended) {
            await activeRoom.disconnect();
            return;
        }
        update();
        stateTimer = setTimeout(refreshAuthorization, roomKind === "stage" ? 4000 : 20_000);
    } catch {
        await activeRoom.disconnect();
    }
}

async function join() {
    if (!Room || !validIdentifier.test(community) || !validIdentifier.test(channel) || !["voice", "stage"].includes(roomKind)) {
        emit({ state: "error", message: "This room request is invalid or the audio library is unavailable." });
        return;
    }
    if (currentRoom) {
        await currentRoom.disconnect();
        currentRoom = undefined;
    }
    leaving = false;
    retry.hidden = true;
    try {
        emit({ state: "connecting", message: "Connecting…" });
        const access = await api("join");
        if (!access.serverUrl?.startsWith("wss://") || typeof access.participantToken !== "string") {
            throw new Error("The audio service returned an invalid room connection.");
        }
        const room = new Room();
        currentRoom = room;
        roomState = access.stage || {};
        room.on(RoomEvent.TrackSubscribed, track => {
            if (track.kind !== Track.Kind.Audio) return;
            const element = track.attach();
            element.muted = deafened;
            audio.appendChild(element);
        });
        room.on(RoomEvent.TrackUnsubscribed, track => track.detach().forEach(element => element.remove()));
        room.on(RoomEvent.AudioPlaybackStatusChanged, () => {
            needsGesture = !room.canPlaybackAudio;
            activate.hidden = !needsGesture;
        });
        const membershipEvents = [
            RoomEvent.ParticipantConnected, RoomEvent.ParticipantDisconnected,
            RoomEvent.ActiveSpeakersChanged, RoomEvent.ParticipantPermissionsChanged,
            RoomEvent.TrackMuted, RoomEvent.TrackUnmuted
        ];
        for (const event of membershipEvents) room.on(event, update);
        room.on(RoomEvent.Reconnecting, () => emit({ state: "connecting", message: "Reconnecting audio…" }));
        room.on(RoomEvent.Reconnected, () => {
            emit({ state: "connected", message: "Connected" });
            update();
        });
        room.on(RoomEvent.Disconnected, disconnected);
        await room.connect(access.serverUrl, access.participantToken);
        if (leaving) {
            await room.disconnect();
            return;
        }
        emit({ state: "connected", message: "Connected" });
        needsGesture = !room.canPlaybackAudio;
        activate.hidden = !needsGesture;
        update();
        refreshAuthorization();
    } catch (error) {
        if (currentRoom) await currentRoom.disconnect();
        currentRoom = undefined;
        emit({ state: "error", message: error.message || "Couldn’t join the audio room." });
        retry.hidden = false;
    }
}

window.kindredlyAudio = {
    async command(action, participant) {
        const room = currentRoom;
        if (!room) return;
        try {
            switch (action) {
            case "leave":
                leaving = true;
                await room.disconnect();
                break;
            case "microphone":
                if (room.localParticipant.permissions?.canPublish !== true) return;
                await room.localParticipant.setMicrophoneEnabled(!room.localParticipant.isMicrophoneEnabled);
                emit({ message: "Connected" });
                break;
            case "deafen":
                deafened = !deafened;
                for (const element of audio.children) element.muted = deafened;
                break;
            case "request":
            case "approve":
            case "decline":
            case "demote":
            case "end":
                if (roomKind !== "stage") return;
                roomState = await api(action, participant);
                if (action === "end") await room.disconnect();
                break;
            }
            update();
        } catch (error) {
            emit({ message: error.name === "NotAllowedError" ? "Microphone access was denied." : error.message });
            update();
        }
    }
};

retry.addEventListener("click", join);
activate.addEventListener("click", async () => {
    if (currentRoom && needsGesture) await currentRoom.startAudio();
});
addEventListener("pagehide", () => {
    leaving = true;
    currentRoom?.disconnect();
});
join();
