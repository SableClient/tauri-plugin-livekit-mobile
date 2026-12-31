//! Thin transport between the guest commands and the native room plugins.
//!
//! Only validation, time-bounded invocation forwarding, and owner-webview
//! event delivery live here; the contract itself is documented in the README.

#[cfg(not(mobile))]
use std::marker::PhantomData;
#[cfg(mobile)]
use std::sync::Arc;
#[cfg(any(mobile, test))]
use std::sync::{Mutex, MutexGuard, PoisonError};

use tauri::Runtime;
#[cfg(mobile)]
use tauri::{
    ipc::{Channel, InvokeResponseBody},
    AppHandle, Emitter, EventTarget,
};

#[cfg(mobile)]
use crate::mobile::{MobileBackend, NativeConnectCallRequest};

use crate::error::{Error, Result};
#[cfg(not(mobile))]
use crate::models::NativeCallConnectionState;
use crate::models::{
    ClearNativeCallLocalVideoOverlayRequest, ClearNativeCallRemoteVideoOverlayRequest,
    ConnectNativeCallRequest, DisconnectNativeCallRequest, EndSystemCallRequest,
    FulfillAnswerCallRequest, FulfillEndCallRequest, GetAudioRoutesRequest, GetAudioRoutesResponse,
    NativeCallCapabilities, NativeCallFailureCode, NativeCallSnapshot,
    ReconcileNativeCallBackendsRequest, ReportConnectedRequest, ReportIncomingCallRequest,
    SetAudioInputRequest, SetAudioRouteRequest, SetNativeCallAudioProcessingRequest,
    SetNativeCallCameraEnabledRequest, SetNativeCallDeafenedRequest,
    SetNativeCallEncryptionKeyRequest, SetNativeCallLocalVideoOverlayRequest,
    SetNativeCallMicrophoneEnabledRequest, SetNativeCallParticipantVolumeRequest,
    SetNativeCallPiPEnabledRequest, SetNativeCallRemoteVideoOverlayRequest,
    SetNativeCallScreenShareEnabledRequest, SetSystemCallMutedRequest, StartSystemCallRequest,
    SwitchNativeCallCameraRequest, SystemCallAction, UpdateCallDisplayRequest,
};
#[cfg(mobile)]
use crate::models::{NativeCallChannelEvent, NativeConnectCallFields};

#[cfg(mobile)]
pub(crate) const NATIVE_CALL_EVENT: &str = "plugin:livekit-mobile://native-call-event";

/// Declares the commands whose bridge-side work is exactly "validate, then
/// forward to native": each entry generates the `NativeCallBridge` method.
///
/// `|r| ...` binds the whole request, so a command validating more than its
/// call id says so in the entry instead of growing a handler.
macro_rules! forwarded_commands {
    (
        $(
            $method:ident($request:ty) -> $output:ty, |$request_ref:ident| $valid:expr;
        )*
    ) => {
        impl<R: Runtime> NativeCallBridge<R> {
            $(
                #[cfg(mobile)]
                pub async fn $method(&self, request: $request) -> Result<$output> {
                    let $request_ref = &request;
                    if !($valid) {
                        return invalid_request();
                    }
                    self.mobile.$method(request).await
                }

                #[cfg(not(mobile))]
                pub async fn $method(&self, _request: $request) -> Result<$output> {
                    unavailable()
                }
            )*
        }
    };
}

forwarded_commands! {
    set_native_call_microphone_enabled(SetNativeCallMicrophoneEnabledRequest) -> NativeCallSnapshot,
        |r| call_id_is_valid(&r.call_id);
    set_native_call_camera_enabled(SetNativeCallCameraEnabledRequest) -> NativeCallSnapshot,
        |r| call_id_is_valid(&r.call_id);
    set_native_call_audio_processing(SetNativeCallAudioProcessingRequest) -> NativeCallSnapshot,
        |r| call_id_is_valid(&r.call_id);
    set_native_call_participant_volume(SetNativeCallParticipantVolumeRequest) -> NativeCallSnapshot,
        |r| call_id_is_valid(&r.call_id)
            && !r.identity.trim().is_empty()
            && r.volume.is_finite();
    set_native_call_screen_share_enabled(SetNativeCallScreenShareEnabledRequest) -> NativeCallSnapshot,
        |r| call_id_is_valid(&r.call_id);
    set_native_call_pip_enabled(SetNativeCallPiPEnabledRequest) -> NativeCallSnapshot,
        |r| call_id_is_valid(&r.call_id);
    set_native_call_deafened(SetNativeCallDeafenedRequest) -> NativeCallSnapshot,
        |r| call_id_is_valid(&r.call_id);
    switch_native_call_camera(SwitchNativeCallCameraRequest) -> NativeCallSnapshot,
        |r| call_id_is_valid(&r.call_id);
    set_native_call_remote_video_overlay(SetNativeCallRemoteVideoOverlayRequest) -> NativeCallSnapshot,
        |r| remote_video_overlay_request_is_valid(r);
    clear_native_call_remote_video_overlay(ClearNativeCallRemoteVideoOverlayRequest) -> NativeCallSnapshot,
        |r| clear_remote_video_overlay_request_is_valid(r);
    set_native_call_local_video_overlay(SetNativeCallLocalVideoOverlayRequest) -> NativeCallSnapshot,
        |r| local_video_overlay_request_is_valid(r);
    clear_native_call_local_video_overlay(ClearNativeCallLocalVideoOverlayRequest) -> NativeCallSnapshot,
        |r| call_id_is_valid(&r.call_id);
    set_native_call_encryption_key(SetNativeCallEncryptionKeyRequest) -> NativeCallSnapshot,
        |r| call_id_is_valid(&r.call_id)
            && encryption_key_material_is_valid(&r.identity, &r.key);
    reconcile_native_call_backends(ReconcileNativeCallBackendsRequest) -> NativeCallSnapshot,
        |r| reconcile_backends_request_is_valid(r);
    start_system_call(StartSystemCallRequest) -> (),
        |r| !r.call_id.trim().is_empty()
            && !r.uuid.trim().is_empty()
            && !r.caller_name.trim().is_empty();
    report_incoming_call(ReportIncomingCallRequest) -> (),
        |r| !r.call_id.trim().is_empty()
            && !r.uuid.trim().is_empty()
            && !r.caller_name.trim().is_empty();
    end_system_call(EndSystemCallRequest) -> (),
        |r| !r.call_id.trim().is_empty();
    set_system_call_muted(SetSystemCallMutedRequest) -> (),
        |r| !r.call_id.trim().is_empty();
    fulfill_answer_call(FulfillAnswerCallRequest) -> (),
        |r| !r.uuid.trim().is_empty();
    fulfill_end_call(FulfillEndCallRequest) -> (),
        |r| !r.uuid.trim().is_empty();
    report_system_call_connected(ReportConnectedRequest) -> (),
        |r| !r.uuid.trim().is_empty();
    get_audio_routes(GetAudioRoutesRequest) -> GetAudioRoutesResponse,
        |r| call_id_is_valid(&r.call_id);
    set_audio_route(SetAudioRouteRequest) -> NativeCallSnapshot,
        |r| call_id_is_valid(&r.call_id)
            && !r.route_id.trim().is_empty();
    set_audio_input(SetAudioInputRequest) -> NativeCallSnapshot,
        |r| call_id_is_valid(&r.call_id)
            && !r.input_id.trim().is_empty();
    update_call_display(UpdateCallDisplayRequest) -> NativeCallSnapshot,
        |r| call_id_is_valid(&r.call_id)
            && !r.caller_name.trim().is_empty();
}

#[cfg(any(mobile, test))]
fn connect_request_is_valid(request: &ConnectNativeCallRequest) -> bool {
    !(request.call_id.trim().is_empty()
        || request.url.trim().is_empty()
        || request.token.trim().is_empty())
        && request
            .encryption_keys
            .iter()
            .all(|key| encryption_key_material_is_valid(&key.identity, &key.key))
}

/// An E2EE key is well-formed when its identity is nonblank and `key` is
/// base64 that decodes to nonempty bytes. The decoded byte length is not
/// constrained: E2EE key sizes are the native side's decision, not the
/// bridge's.
#[cfg(any(mobile, test))]
fn encryption_key_material_is_valid(identity: &str, key: &str) -> bool {
    use base64::Engine;
    !identity.trim().is_empty()
        && base64::engine::general_purpose::STANDARD
            .decode(key)
            .map(|bytes| !bytes.is_empty())
            .unwrap_or(false)
}

#[cfg(any(mobile, test))]
fn reconcile_backends_request_is_valid(request: &ReconcileNativeCallBackendsRequest) -> bool {
    let mut ids = std::collections::HashSet::new();
    call_id_is_valid(&request.call_id)
        && request.backends.iter().all(|backend| {
            !backend.id.trim().is_empty()
                && !backend.url.trim().is_empty()
                && !backend.token.trim().is_empty()
                && ids.insert(backend.id.as_str())
        })
        && ids.contains(request.publisher_id.as_str())
}

#[cfg(any(mobile, test))]
fn call_id_is_valid(call_id: &str) -> bool {
    !call_id.trim().is_empty()
}

#[cfg(any(mobile, test))]
fn video_clip_is_valid(clip: &crate::models::NativeCallVideoClip) -> bool {
    clip.x.is_finite()
        && clip.y.is_finite()
        && clip.width.is_finite()
        && clip.width >= 0.0
        && clip.height.is_finite()
        && clip.height >= 0.0
}

#[cfg(any(mobile, test))]
fn remote_video_overlay_request_is_valid(request: &SetNativeCallRemoteVideoOverlayRequest) -> bool {
    call_id_is_valid(&request.call_id)
        && !request.participant_identity.trim().is_empty()
        && !request.track_id.trim().is_empty()
        && request.x.is_finite()
        && request.y.is_finite()
        && request.width.is_finite()
        && request.width > 0.0
        && request.height.is_finite()
        && request.height > 0.0
        && request.device_pixel_ratio.is_finite()
        && request.device_pixel_ratio > 0.0
        && request.clip.as_ref().is_none_or(video_clip_is_valid)
}

#[cfg(any(mobile, test))]
fn clear_remote_video_overlay_request_is_valid(
    request: &ClearNativeCallRemoteVideoOverlayRequest,
) -> bool {
    call_id_is_valid(&request.call_id)
        && request
            .track_id
            .as_deref()
            .is_none_or(|track_id| !track_id.trim().is_empty())
}

#[cfg(any(mobile, test))]
fn local_video_overlay_request_is_valid(request: &SetNativeCallLocalVideoOverlayRequest) -> bool {
    call_id_is_valid(&request.call_id)
        && request.x.is_finite()
        && request.y.is_finite()
        && request.width.is_finite()
        && request.width > 0.0
        && request.height.is_finite()
        && request.height > 0.0
        && request.device_pixel_ratio.is_finite()
        && request.device_pixel_ratio > 0.0
        && request.clip.as_ref().is_none_or(video_clip_is_valid)
}

#[cfg(mobile)]
fn invalid_request<T>() -> Result<T> {
    Err(Error::failure(NativeCallFailureCode::InvalidRequest))
}

#[cfg(not(mobile))]
fn unavailable<T>() -> Result<T> {
    Err(Error::failure(NativeCallFailureCode::Unavailable))
}

#[cfg(not(mobile))]
fn idle_snapshot() -> NativeCallSnapshot {
    NativeCallSnapshot {
        revision: 0,
        call_id: None,
        connection_state: NativeCallConnectionState::Idle,
        microphone_enabled: false,
        camera_enabled: false,
        screen_share_enabled: false,
        participant_count: 0,
        remote_participants: Vec::new(),
        last_error: None,
        local_connection_quality: None,
        subscriber_backends: Vec::new(),
        local_speaking: false,
        local_encryption_state: None,
        deafened: false,
        screen_share_audio_enabled: false,
    }
}

/// The webview that receives a call's snapshots.
#[cfg(any(mobile, test))]
#[derive(Default)]
struct Owner(Mutex<Option<CallOwner>>);

#[cfg(any(mobile, test))]
struct CallOwner {
    call_id: String,
    label: String,
}

#[cfg(any(mobile, test))]
impl Owner {
    fn slot(&self) -> MutexGuard<'_, Option<CallOwner>> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn assign(&self, call_id: &str, label: &str) {
        *self.slot() = Some(CallOwner {
            call_id: call_id.to_owned(),
            label: label.to_owned(),
        });
    }

    fn claim(&self, call_id: &str, label: &str) -> bool {
        let mut slot = self.slot();
        if slot.is_some() {
            return false;
        }
        *slot = Some(CallOwner {
            call_id: call_id.to_owned(),
            label: label.to_owned(),
        });
        true
    }

    fn release(&self, call_id: &str) {
        self.slot().take_if(|owner| owner.call_id == call_id);
    }

    fn label(&self, call_id: &str) -> Option<String> {
        self.slot()
            .as_ref()
            .filter(|owner| owner.call_id == call_id)
            .map(|owner| owner.label.clone())
    }
}

pub struct NativeCallBridge<R: Runtime> {
    #[cfg(mobile)]
    app: AppHandle<R>,
    #[cfg(mobile)]
    mobile: MobileBackend<R>,
    #[cfg(mobile)]
    owner: Arc<Owner>,
    #[cfg(not(mobile))]
    _runtime: PhantomData<fn() -> R>,
}

#[cfg(not(mobile))]
impl<R: Runtime> NativeCallBridge<R> {
    pub(crate) fn new() -> Self {
        Self {
            _runtime: PhantomData,
        }
    }

    pub async fn get_native_call_capabilities(&self) -> Result<NativeCallCapabilities> {
        Ok(NativeCallCapabilities::current())
    }

    pub async fn connect_native_call(
        &self,
        _request: ConnectNativeCallRequest,
        _owner_label: String,
    ) -> Result<NativeCallSnapshot> {
        unavailable()
    }

    pub async fn disconnect_native_call(
        &self,
        _request: DisconnectNativeCallRequest,
    ) -> Result<NativeCallSnapshot> {
        unavailable()
    }

    pub async fn get_native_call_state(&self, _caller_label: String) -> Result<NativeCallSnapshot> {
        Ok(idle_snapshot())
    }

    pub async fn drain_pending_system_call_actions(&self) -> Result<Vec<SystemCallAction>> {
        unavailable()
    }

    pub async fn get_voip_token(&self) -> Result<Option<String>> {
        Ok(None)
    }
}

#[cfg(mobile)]
impl<R: Runtime> NativeCallBridge<R> {
    pub(crate) fn new(app: AppHandle<R>, mobile: MobileBackend<R>) -> Self {
        Self {
            app,
            mobile,
            owner: Arc::default(),
        }
    }

    pub async fn get_native_call_capabilities(&self) -> Result<NativeCallCapabilities> {
        self.mobile.get_native_call_capabilities().await
    }

    pub async fn connect_native_call(
        &self,
        request: ConnectNativeCallRequest,
        owner_label: String,
    ) -> Result<NativeCallSnapshot> {
        if !connect_request_is_valid(&request) {
            return invalid_request();
        }
        let call_id = &request.call_id;
        // Snapshots can arrive before the connect resolves.
        let claimed = self.owner.claim(call_id, &owner_label);
        let result = self.connect(&request).await;
        let running = match &result {
            Ok(snapshot) => snapshot.is_live(),
            // The native state stayed unknown, so a room may still be running.
            Err(Error::Timeout) => true,
            Err(_) => false,
        };
        if running && !claimed {
            self.owner.assign(call_id, &owner_label);
        } else if claimed && !running {
            self.owner.release(call_id);
        }
        result
    }

    async fn connect(&self, request: &ConnectNativeCallRequest) -> Result<NativeCallSnapshot> {
        let result = self
            .mobile
            .connect_native_call(NativeConnectCallRequest {
                fields: NativeConnectCallFields {
                    call_id: &request.call_id,
                    url: &request.url,
                    token: &request.token,
                    microphone_enabled: request.microphone_enabled,
                    encryption_keys: &request.encryption_keys,
                    ice_servers: request.ice_servers.as_deref(),
                    reconnect_attempts: request.reconnect_attempts,
                    audio_processing: request.audio_processing,
                    caller_name: request.caller_name.as_deref(),
                    video: &request.video,
                },
                channel: self.event_channel(request.call_id.clone()),
            })
            .await;
        if !matches!(result, Err(Error::Timeout)) {
            return result;
        }
        // The native connect may still be resolving: cancel it and report the
        // state the native side ends up in.
        let _ = self
            .mobile
            .cancel_native_call_connect(DisconnectNativeCallRequest {
                call_id: request.call_id.clone(),
            })
            .await;
        self.mobile
            .get_native_call_state()
            .await
            .map_err(|_| Error::Timeout)
    }

    pub async fn disconnect_native_call(
        &self,
        request: DisconnectNativeCallRequest,
    ) -> Result<NativeCallSnapshot> {
        if !call_id_is_valid(&request.call_id) {
            return invalid_request();
        }
        let call_id = request.call_id.clone();
        let result = self.mobile.disconnect_native_call(request).await;
        if matches!(&result, Ok(snapshot) if !snapshot.is_live()) {
            self.owner.release(&call_id);
        }
        result
    }

    /// The first webview to query an unowned live room, for example after its
    /// owner was destroyed, becomes its owner.
    pub async fn get_native_call_state(&self, caller_label: String) -> Result<NativeCallSnapshot> {
        let snapshot = self.mobile.get_native_call_state().await?;
        if let Some(call_id) = snapshot.call_id.as_deref().filter(|_| snapshot.is_live()) {
            self.owner.claim(call_id, &caller_label);
        }
        Ok(snapshot)
    }

    pub async fn drain_pending_system_call_actions(&self) -> Result<Vec<SystemCallAction>> {
        self.mobile.drain_pending_system_call_actions().await
    }

    pub async fn get_voip_token(&self) -> Result<Option<String>> {
        self.mobile.get_voip_token().await
    }

    fn event_channel(&self, call_id: String) -> Channel<NativeCallChannelEvent> {
        let app = self.app.clone();
        let owner = self.owner.clone();
        Channel::new(move |body: InvokeResponseBody| {
            if let Ok(NativeCallChannelEvent::SnapshotChanged { snapshot }) = body.deserialize() {
                if let Some(label) = owner.label(&call_id) {
                    let live = snapshot.is_live();
                    let _ = app.emit_to(EventTarget::webview(label), NATIVE_CALL_EVENT, snapshot);
                    if !live {
                        owner.release(&call_id);
                    }
                }
            }
            Ok(())
        })
    }
}

#[cfg(test)]
mod tests {
    use super::{
        call_id_is_valid, clear_remote_video_overlay_request_is_valid, connect_request_is_valid,
        encryption_key_material_is_valid, local_video_overlay_request_is_valid,
        reconcile_backends_request_is_valid, remote_video_overlay_request_is_valid, Owner,
    };
    use crate::models::{
        ClearNativeCallRemoteVideoOverlayRequest, ConnectNativeCallRequest, EncryptionKey,
        NativeCallBackend, NativeCallVideoClip, ReconcileNativeCallBackendsRequest,
        SetNativeCallLocalVideoOverlayRequest, SetNativeCallRemoteVideoOverlayRequest,
    };

    fn clip(x: f64, y: f64, width: f64, height: f64) -> NativeCallVideoClip {
        NativeCallVideoClip {
            x,
            y,
            width,
            height,
        }
    }

    fn connect_request(call_id: &str) -> ConnectNativeCallRequest {
        ConnectNativeCallRequest {
            audio_processing: Default::default(),
            call_id: call_id.into(),
            url: "wss://livekit.example".into(),
            token: "jwt".into(),
            microphone_enabled: true,
            encryption_keys: Vec::new(),
            ice_servers: None,
            reconnect_attempts: None,
            caller_name: None,
            video: Default::default(),
        }
    }

    fn backend(id: &str) -> NativeCallBackend {
        NativeCallBackend {
            id: id.into(),
            url: "wss://livekit.example".into(),
            token: "jwt".into(),
        }
    }

    fn reconcile_request(
        publisher_id: &str,
        backends: Vec<NativeCallBackend>,
    ) -> ReconcileNativeCallBackendsRequest {
        ReconcileNativeCallBackendsRequest {
            call_id: "call".into(),
            publisher_id: publisher_id.into(),
            backends,
        }
    }

    #[test]
    fn only_the_owned_call_delivers_snapshots() {
        let owner = Owner::default();
        assert!(owner.claim("first", "main"));
        assert_eq!(owner.label("first").as_deref(), Some("main"));
        assert_eq!(owner.label("second"), None);
        assert!(!owner.claim("second", "other"));
        assert_eq!(owner.label("first").as_deref(), Some("main"));
        owner.assign("second", "other");
        assert_eq!(owner.label("first"), None);
        assert_eq!(owner.label("second").as_deref(), Some("other"));
    }

    #[test]
    fn a_cancelled_connect_keeps_the_next_call_owned() {
        let owner = Owner::default();
        assert!(owner.claim("first", "main"));
        owner.release("first");
        assert!(owner.claim("second", "main"));
        owner.release("first");
        assert_eq!(owner.label("second").as_deref(), Some("main"));
    }

    #[test]
    fn reconcile_validation_requires_complete_distinct_backends_with_the_publisher() {
        assert!(reconcile_backends_request_is_valid(&reconcile_request(
            "a",
            vec![backend("a"), backend("b")]
        )));

        assert!(!reconcile_backends_request_is_valid(&reconcile_request(
            "c",
            vec![backend("a"), backend("b")]
        )));
        assert!(!reconcile_backends_request_is_valid(&reconcile_request(
            "a",
            vec![backend("a"), backend("a")]
        )));
        let mut blank_token = backend("b");
        blank_token.token = " ".into();
        assert!(!reconcile_backends_request_is_valid(&reconcile_request(
            "a",
            vec![backend("a"), blank_token]
        )));
    }

    #[test]
    fn connect_validation_requires_nonempty_fields() {
        assert!(connect_request_is_valid(&connect_request("call")));

        assert!(!connect_request_is_valid(&connect_request(" ")));
        let mut blank_url = connect_request("call");
        blank_url.url = String::new();
        assert!(!connect_request_is_valid(&blank_url));
        let mut blank_token = connect_request("call");
        blank_token.token = "  ".into();
        assert!(!connect_request_is_valid(&blank_token));
    }

    #[test]
    fn encryption_key_material_validation() {
        // "secret" padded and "other" unpadded-well-formed base64.
        assert!(encryption_key_material_is_valid("@alice:e.org", "c2VjcmV0"));
        assert!(!encryption_key_material_is_valid(" ", "c2VjcmV0"));
        assert!(!encryption_key_material_is_valid("@alice:e.org", ""));
        assert!(!encryption_key_material_is_valid("@alice:e.org", "   "));
        assert!(!encryption_key_material_is_valid(
            "@alice:e.org",
            "not base64!!"
        ));
        // Wrong padding / truncated input is rejected.
        assert!(!encryption_key_material_is_valid(
            "@alice:e.org",
            "c2VjcmV="
        ));
    }

    #[test]
    fn connect_validation_rejects_invalid_encryption_keys() {
        let mut request = connect_request("call");
        request.encryption_keys = vec![
            EncryptionKey {
                identity: "@alice:e.org".into(),
                key_index: 0,
                key: "c2VjcmV0".into(),
            },
            EncryptionKey {
                identity: "@bob:e.org".into(),
                key_index: 1,
                key: "b3RoZXI=".into(),
            },
        ];
        assert!(connect_request_is_valid(&request));

        request.encryption_keys[1].key = "!!!".into();
        assert!(!connect_request_is_valid(&request));
        request.encryption_keys[1].key = "b3RoZXI=".into();
        request.encryption_keys[0].identity = "  ".into();
        assert!(!connect_request_is_valid(&request));
    }

    #[test]
    fn call_id_validation_rejects_empty_and_blank() {
        assert!(call_id_is_valid("call"));
        assert!(!call_id_is_valid(""));
        assert!(!call_id_is_valid("   "));
    }

    #[test]
    fn remote_video_overlay_validation_requires_identifiers_and_valid_geometry() {
        let request = SetNativeCallRemoteVideoOverlayRequest {
            call_id: "call".into(),
            participant_identity: "@alice:example.org".into(),
            track_id: "TR_abcdef".into(),
            x: -120.0,
            y: -50.0,
            width: 320.0,
            height: 180.0,
            device_pixel_ratio: 2.0,
            clip: None,
        };
        assert!(remote_video_overlay_request_is_valid(&request));

        for invalid in [f64::NAN, f64::INFINITY, 0.0, -1.0] {
            let mut invalid_request = request.clone();
            invalid_request.width = invalid;
            assert!(!remote_video_overlay_request_is_valid(&invalid_request));
        }
        let mut invalid_x = request.clone();
        invalid_x.x = f64::NAN;
        assert!(!remote_video_overlay_request_is_valid(&invalid_x));
        let mut invalid_y = request.clone();
        invalid_y.y = f64::INFINITY;
        assert!(!remote_video_overlay_request_is_valid(&invalid_y));
        let mut invalid_height = request.clone();
        invalid_height.height = 0.0;
        assert!(!remote_video_overlay_request_is_valid(&invalid_height));
        let mut invalid_dpr = request.clone();
        invalid_dpr.device_pixel_ratio = 0.0;
        assert!(!remote_video_overlay_request_is_valid(&invalid_dpr));
        for invalid in [f64::NAN, f64::INFINITY, -1.0] {
            let mut invalid_clip = request.clone();
            invalid_clip.clip = Some(clip(0.0, 0.0, invalid, 10.0));
            assert!(!remote_video_overlay_request_is_valid(&invalid_clip));
            invalid_clip.clip = Some(clip(0.0, 0.0, 10.0, invalid));
            assert!(!remote_video_overlay_request_is_valid(&invalid_clip));
        }
        let mut invalid_clip_x = request.clone();
        invalid_clip_x.clip = Some(clip(f64::NAN, 0.0, 10.0, 10.0));
        assert!(!remote_video_overlay_request_is_valid(&invalid_clip_x));
        let mut invalid_clip_y = request.clone();
        invalid_clip_y.clip = Some(clip(0.0, f64::INFINITY, 10.0, 10.0));
        assert!(!remote_video_overlay_request_is_valid(&invalid_clip_y));
        let mut empty_clip = request.clone();
        empty_clip.clip = Some(clip(-40.0, 5.0, 0.0, 0.0));
        assert!(remote_video_overlay_request_is_valid(&empty_clip));
        let mut blank_track = request;
        blank_track.track_id = " ".into();
        assert!(!remote_video_overlay_request_is_valid(&blank_track));
    }

    #[test]
    fn remote_video_overlay_clear_accepts_one_track_or_all() {
        let clear =
            |call_id: &str, track_id: Option<&str>| ClearNativeCallRemoteVideoOverlayRequest {
                call_id: call_id.into(),
                track_id: track_id.map(Into::into),
            };
        assert!(clear_remote_video_overlay_request_is_valid(&clear(
            "call", None
        )));
        assert!(clear_remote_video_overlay_request_is_valid(&clear(
            "call",
            Some("TR_abcdef")
        )));
        assert!(!clear_remote_video_overlay_request_is_valid(&clear(
            "call",
            Some(" ")
        )));
        assert!(!clear_remote_video_overlay_request_is_valid(&clear(
            " ", None
        )));
    }

    #[test]
    fn local_video_overlay_validation_requires_valid_geometry_and_call_id() {
        let request = SetNativeCallLocalVideoOverlayRequest {
            call_id: "call".into(),
            x: -120.0,
            y: -50.0,
            width: 320.0,
            height: 180.0,
            device_pixel_ratio: 2.0,
            clip: None,
        };
        assert!(local_video_overlay_request_is_valid(&request));

        for invalid in [f64::NAN, f64::INFINITY, 0.0, -1.0] {
            let mut invalid_request = request.clone();
            invalid_request.width = invalid;
            assert!(!local_video_overlay_request_is_valid(&invalid_request));
        }
        let mut invalid_x = request.clone();
        invalid_x.x = f64::NAN;
        assert!(!local_video_overlay_request_is_valid(&invalid_x));
        let mut invalid_y = request.clone();
        invalid_y.y = f64::INFINITY;
        assert!(!local_video_overlay_request_is_valid(&invalid_y));
        let mut invalid_dpr = request.clone();
        invalid_dpr.device_pixel_ratio = 0.0;
        assert!(!local_video_overlay_request_is_valid(&invalid_dpr));
        for invalid in [f64::NAN, f64::INFINITY, -1.0] {
            let mut invalid_clip = request.clone();
            invalid_clip.clip = Some(clip(0.0, 0.0, invalid, 10.0));
            assert!(!local_video_overlay_request_is_valid(&invalid_clip));
            invalid_clip.clip = Some(clip(0.0, 0.0, 10.0, invalid));
            assert!(!local_video_overlay_request_is_valid(&invalid_clip));
        }
        let mut invalid_clip_x = request.clone();
        invalid_clip_x.clip = Some(clip(f64::NAN, 0.0, 10.0, 10.0));
        assert!(!local_video_overlay_request_is_valid(&invalid_clip_x));
        let mut empty_clip = request.clone();
        empty_clip.clip = Some(clip(-40.0, 5.0, 0.0, 0.0));
        assert!(local_video_overlay_request_is_valid(&empty_clip));
        let mut blank_call = request;
        blank_call.call_id = " ".into();
        assert!(!local_video_overlay_request_is_valid(&blank_call));
    }

    #[cfg(not(mobile))]
    #[test]
    fn desktop_idle_snapshot_has_empty_room_projection() {
        let idle = super::idle_snapshot();
        assert_eq!(idle.revision, 0);
        assert_eq!(idle.call_id, None);
        assert_eq!(idle.remote_participants, Vec::new());
        assert!(!idle.is_live());
    }
}
