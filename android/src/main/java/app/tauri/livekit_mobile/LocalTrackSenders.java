package app.tauri.livekit_mobile;

import io.livekit.android.room.track.LocalAudioTrack;
import io.livekit.android.room.track.LocalVideoTrack;
import io.livekit.android.room.track.Track;
import livekit.org.webrtc.RtpSender;

/** {@code sender} is internal to LiveKit's Kotlin module, which only Java can see past. */
final class LocalTrackSenders {
    private LocalTrackSenders() {}

    static RtpSender of(Track track) {
        if (track instanceof LocalAudioTrack) {
            return ((LocalAudioTrack) track).getSender$livekit_android_sdk_release();
        }
        if (track instanceof LocalVideoTrack) {
            return ((LocalVideoTrack) track).getSender$livekit_android_sdk_release();
        }
        return null;
    }
}
