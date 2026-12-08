# Upstream sync

The fork merges upstream `m1k1o/neko` `master`; it never overwrites. In a conflict, upstream's
implementation is the standard. Fork code stays only where switching would remove a fork capability
(media delivery and HLS, adaptive quality, view-only, the queued WebSocket writer), layered on top of
upstream's code. Take upstream's tests as the base and add the fork's checks with the same fakes. Each
merge is reviewed in its pull request; this file lists what stays different afterwards. Last merged
upstream commit: `4cc7798` (PR #41, 2026-12-07).

## Deliberate divergences

| Area | Upstream | Fork | Why |
| --- | --- | --- | --- |
| WebSocket writes and teardown (#728) | `peer.mu` around synchronous writes; `Destroy()` sends, then closes | Queued `utils.WebSocketWriter`; `Destroy()` uses `CloseAfterJSON`; `connect()` closes after the writer flushed | A slow client cannot block broadcasts, and `SYSTEM_DISCONNECT` arrives before the close. Upstream's #728 tests pass. |
| Peer teardown (#740, #743) | Destroys the WebRTC peer | Also revokes the session's media delivery in `profileChanged`, `Delete` and `Disconnect` | Deliveries belong to the fork's media layer; covered by `session/delivery_test.go`. |
| `signalRequest` | Creates the peer, then validates the selection | Validates first, destroys a partly built peer | No peer for an empty selection, no leaked peer. |
| Capture subscriptions (#699) | `EncodedStream.Subscribe`, `EncodedMediaSource` | Listener API (`StreamSinkManager`) behind the fork's `EncodedMediaProvider` | WebRTC and HLS consume the provider. See below. |
| Capture config | Pipeline IDs as configured | `nominal_bitrate`, ID derivation that respects it, nil-safe shorthand hook | Adaptive quality. |
| `apps/brave` | Locked-down `policies.json` | Only the restrictions a shared session needs (extensions, downloads, upload dialogs allowed); `RestoreOnStartup: 1`, also in `apps/helium` | Extensions are installed by hand; history and tabs are kept, also when `desktop.empty_timeout` restarts the browser. |
| `apps/brave/supervisord*.conf` | `command=` only | `stopasgroup=true` and `--no-default-browser-check` | `/usr/bin/brave-browser` does not forward the stop signal; without it Brave is killed and loses its tabs. |
| `apps/helium` | does not exist | Fork-only app, also started through `runtime/chromium-unlock`, with `stopasgroup=true` like Brave | Keeps Helium's profile (`helium/` subdirectory) free of stale locks; stopping it for an empty room ends the whole browser. |
| Room settings and chat images (#737, #745) | In upstream's `features/settings/Settings.tsx` (title tooltips) | The same switches in `client/src/fork/settings/Settings.tsx`: the four room settings in the admins' Room section with their description as a hint below, "Show Images in Chat" in the Chat section; the new strings translated into every language | The fork shows its own settings tab; a tooltip does not reach a phone. |
| GStreamer bus watch | Kept after `gstreamer_pipeline_destory` | Removed on destroy (`pkg/gst/gst.c`, `TestDestroyClosesPipelineFiles`) | Every stopped pipeline leaked two file descriptors. Ported from kernel/neko `5aee0d28`; not in upstream yet. |
| Screen modes | `ChangeScreenSize` rounds the width to 8; libxcvt's rounded clock makes some sizes fail (`unsupported screen rate`) | Exact size and rate (`pkg/xorg`, `TestNewScreenModeInfo`); width and height are only made even | 4:2:0 encoders refuse odd sizes. Ported from kernel/neko `abe9ac59` and `38fca647`; not in upstream yet. |
| Empty room (#757) | Browser keeps running | `desktop.empty_timeout` and `desktop.empty_program` stop the browser through supervisorctl and start it on the next connect (`desktop/empty.go`) | A media key does not pause Brave in the neko image; upstream's #757 is an open request. |
| Client | React client | Design in `client/src/fork/`; trackpad, `setInputMode` and `HLSTransport` in `client/core`; other fork code marked "the fork" | See `client/src/fork/README.md`. |

## Capture subscription API (#699)

The fork kept its `capture/manager.go`, `streamselector.go`, `streamsink.go`, `pkg/types/capture.go` and
`webrtc/{manager,peer,track}.go`, and ported upstream's concrete fixes instead: leaky one-frame raw video
queues (#712, `TestVideoConfigGetPipelineQueues`); sample duration from the PTS gap with the
`neko_capture_streamsink_frames` counter (only valid PTS values count, gaps above 10 s keep the buffer
duration); no-copy appsink delivery (`gst_buffer_map`) combined with the fork's PTS/DTS, validity flags
and caps. Bitrate locking, the RTCP PLI goroutine exit and the empty video ID guard were already fixed in
the fork. Every sync will conflict in these files again; moving `capture/media.go` onto `Subscribe` is a
separate task.

## Rollback note

`setup.sh --rollback` to an image built before PR #37 has no `chromium-unlock` and Compose no longer has
the `cleanup` service: after an unclean stop, delete `SingletonLock`, `SingletonSocket` and
`SingletonCookie` from `NEKO_PROFILE_DIR` by hand.
