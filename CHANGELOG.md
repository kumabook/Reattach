# Changelog

## 3.0.1 — Daemon released 2026-12-03; iOS released 2026-12-04

### Daemon

- Permission notifications follow the iPhone's language: reattachd sends the title, and the body when no prompt was captured, as localization keys instead of fixed Japanese text. Apps before 3.0.1 show them in English.
- `reattachd setup` without `--url` works for Reattach Anywhere, your own relay and same Wi-Fi even when the data directory has no saved server URL (set up before reattachd saved it): it rebuilds the pairing URL from the saved relay or local network setting.

### Relay

- A relay deployed without the App Store Server API key serves every device without asking for the subscription, so you can run your own relay on a free Cloudflare account and use it with `reattachd init --relay`. See `relay/README.md`.

### iOS

- Pairing with your own relay (`reattachd init --relay`, see `relay/README.md`) is part of Reattach Pro; the Reattach Anywhere relay still takes the subscription.
- The app sends the Reattach Anywhere subscription only to the Reattach Anywhere relay.
- The QR code scanner's title stays readable over a bright camera image.
- When the camera is off for Reattach, the scanner says so and opens Settings instead of staying black.
- Demo mode has a Set Up a Server button that leaves the demo and returns to setup.
- Setup and the pairing screen say the first month of Reattach Anywhere is free without quoting the monthly price; the subscription screen still shows it.
- App Settings lists your own relay among the Reattach Pro features.
- Japanese text for the permission notifications reattachd now sends as localization keys.
- A pane opened from a tapped notification shows its contents and takes the keyboard; it was black until Refresh, because SwiftUI reported the pushed pane as gone and the app stopped its stream.
- The command list has a + button that adds a saved command on the spot. It was the only way in from direct input, which keeps no history to save from; the list's empty state pointed at an Edit button it didn't have.

## 3.0.0 — Daemon released 2026-12-01; iOS released 2026-12-02

### Daemon

- `reattachd init --anywhere` connects through Reattach Anywhere, a relay at `anywhere.tmux.kumabook.tokyo`: no VPN, domain or inbound port. Pairing needs the Reattach Anywhere subscription in Reattach 3.0.0 or later; one subscription covers up to eight machines.
- `reattachd init --lan` pairs devices on the same Wi-Fi directly, with no relay and no subscription.
- Both modes encrypt traffic end to end between the device and reattachd with Noise (`Noise_IK_25519_ChaChaPoly_SHA256`). The relay only forwards ciphertext. Requests and WebSocket streams share one Noise channel, and the Apple Watch and widgets use a one-shot Noise exchange over plain HTTP.
- Pairing QR codes for these modes carry the computer's name, so the app names the server after it.
- reattachd pings the relay and reconnects when it stops answering, and the relay reports a machine silent for 75 seconds as offline.
- `reattachd init --relay <wss://…>` uses a relay you host yourself (`relay/` in this repository).
- Existing connections (Tailscale, your own domain, plain HTTP on a local network) work as before with Reattach 2.x.

### iOS

- Reattach Anywhere: scan the QR code from `reattachd init --anywhere` to reach the computer on the go, with no VPN or domain. It is a monthly subscription with the first month free, offered on the Anywhere setup step and in App Settings.
- Same Wi-Fi: scan the QR code from `reattachd init --lan` to connect directly, encrypted and free.
- The first screens ask where Reattach will be used and how to connect, and show the matching `reattachd init` command.
- App Settings has a Write a Review link. After the tenth permission request answered, the system review prompt may appear once.
- Reattach Anywhere and same Wi-Fi connections need reattachd 3.0.0 or later.

## 2.2.1 — Daemon released 2026-11-30

### Daemon

- Arrow keys, Home, End, function keys and other special keys sent in direct input reach the pane again. Released tmux versions (through 3.8) turn a key sent with `send-keys -K` into a stray letter when no binding consumes it (Up arrived as `n`), so such keys now go to the pane directly. Prefix keys, keys bound in the current key table, and keys in copy mode still go through the client.

## 2.2.0 — Daemon, iOS and watchOS released 2026-11-30

### Daemon

- `POST /windows` takes an optional `cwd`. `~` expands to the home directory, and a directory that does not exist is rejected instead of tmux silently opening the window in the home directory. Without `cwd`, the window still opens in the target pane's current directory.

### iOS and watchOS

- New Window asks where to open the shell: the current pane's directory, another pane's directory in the session, the home directory, or a typed path. With several sessions, the session can be chosen too. Without an open pane, the session's active pane is used instead of its first pane.
- Favorite directories per server, shown at the top of New Window. Three without Reattach Pro.
- Direct input mode has a saved commands key at the start of the helper row, and ⌘⇧B opens saved commands. Text typed before choosing a command is sent first.
- Older daemons ignore the chosen directory and open the window in the current pane's directory.

## 2.1.1 — Daemon released 2026-11-28; iOS and watchOS 2.1.1 released 2026-11-30

### iOS and watchOS

- Apple Watch accepts the Reattach Pro purchase state sent by the iPhone app. Its own App Store entitlements can lag behind a purchase made on iPhone, which left replies locked.
- App Settings shows whether Reattach Pro is purchased, with upgrade and restore purchase.
- App Settings opens from the main screen instead of the server list. Server settings use a desktop icon, and close without saving when opened from the main screen.
- Sheet buttons (close, cancel, save, create) are icons, so they join the toolbar side bar on iPhone Duo instead of staying behind as text.
- Widgets show the last update time on the unread row instead of a relative time that ticks.

### Daemon

- `reattachd init` connects Reattach for Mac only when the installed version supports it. With Reattach for Mac 2.0.1, it previously waited two minutes before giving up.
- The install script downloads the glibc build on aarch64 Linux, which has no musl build.

## 2.1.0 — Daemon released 2026-11-28; iOS, watchOS and Mac 2.1.0 released (Mac on 2026-11-30)

### Daemon

- Add `reattachd init`, which sets up a computer in one command: it detects Tailscale (or takes `--url` for Cloudflare Tunnel and other HTTPS proxies), installs a LaunchAgent on macOS or a systemd user service on Linux, offers to install the Claude Code and Codex hooks, connects Reattach for Mac on the same Mac, and shows the pairing QR code. `reattachd setup` then works without `--url`.
- Find the Tailscale CLI inside the Mac App Store app when it is not on `PATH`.
- Add `GET /attention/prompts` and `POST /attention/respond` so the Apple Watch app can show a permission request's choices and answer it. A reply is sent only when the prompt on screen still matches.
- Send widget pushes to the Apple Watch widgets as well as the iPhone widgets. Each platform keeps its own registration, and switching an install between the development and production APNs environments replaces the old registration.
- Stop sending notifications to devices removed with `reattachd devices revoke`, and remove APNs tokens that Apple reports as unregistered.
- Keep setup tokens created by `reattachd setup` while paired devices are active. Previously the daemon could overwrite them within seconds, so the QR code was rejected as invalid.
- Keep the desktop tmux selection when the app's stream reconnects.

### iOS, watchOS and Mac

- New Apple Watch app: see pending permission requests, read them, and reply with a tap (replying requires Reattach Pro). Watch complications and Smart Stack widgets show the pending count. A setting shows the choices above the request details.
- First launch shows the commands to run on the computer, with a copy button, and asks for notification permission after pairing.
- Direct input shows esc, ctrl, tab, arrow and symbol keys above the on-screen keyboard. ⌘⇧P opens permission requests and ⌘⇧I switches the input mode.
- Command history keeps 100 entries for everyone.
- Reattach for Mac accepts the whole setup URL, and `reattachd init` can connect it directly.
- Update reattachd to 2.1.0 for the Watch app, `reattachd init`, and widget updates on Apple Watch.

## 2.0.4 — Daemon release in preparation; iOS 2.0.1 in preparation

### Daemon

- Report whether Claude Code or Codex is working in each pane, detected from "esc to interrupt" on its screen, as `agent` in `GET /activity`.
- Use tmux's window activity flag as the unread state for windows with `monitor-activity` enabled, so unread matches the tmux status line.

### iOS and Mac

- Show a pulsing purple dot for panes where a coding agent is working; running panes are not counted as unread, and the widget shows a separate running count.
- Follow tmux's activity flag for unread panes; a pane is marked read when opened, including after moving between panes.
- Update reattachd to 2.0.4 for these indicators.

## 2.0.3 — Daemon released 2026-11-16

### Daemon

- Track unread pane output per paired device with `GET /activity` and `POST /activity/read`. Read receipts are persisted, and an older acknowledgement cannot clear newer output.
- Send silent WidgetKit push updates when permission requests or unread counts change, using tokens registered through `/widget-devices`. Visible notification banners are not affected.
- Apply each device's notification preference (all notifications, permission requests only, or off) to both APNs environments.
- Detect Codex tool-permission prompts that end with "enter to submit | esc to cancel".

### iOS

- Add Home Screen widgets showing pending permission requests and unread panes across all configured servers.
- Show permission requests from every server in one inbox; replies use the request's own server.
- Mark panes with unread output in blue, separately from orange permission requests.
- Choose all notifications, permission requests only, or none in App Settings.
- Optionally open new permission requests automatically while using the app, and close the inbox when no requests remain.
- Improve Codex tool-permission option parsing and fix pull-to-refresh reopening the last pane.
- Requires reattachd 2.0.3 or later for widgets, unread indicators, and notification preferences.

## 2.0.2 — Daemon released 2026-11-11

- Preserve a newly registered permission request when an earlier screen check finishes. Each registration has a unique generation, so repeated requests for the same command in the same second are not removed by a stale check.
- No iOS app update is required for this fix.

## 2.0.1 — Daemon released 2026-11-10; iOS 2.0.0 awaiting review

### Daemon

- Add an API to split a pane left and right or top and bottom, and advertise it on pane streams so the app shows split actions only when the daemon supports them.
- Clear a pending coding-agent request once its prompt has left the pane, such as after a denial, an interruption, or an approved tool that is still running.
- Detect visible Codex command approvals even when a lifecycle hook was missed.

### iOS

- Split the selected pane from the display-mode menu while the tmux layout is shown.
- Create a window without a selected pane, and close the permission inbox once every request has been answered.

## 2.0.0 — Daemon released 2026-11-08; iOS awaiting review

### iOS

- Reproduce horizontal, vertical, and mixed tmux pane layouts; scroll panes independently and choose between the selected pane and the tmux layout.

- Follow the configured tmux prefix and copy-mode key bindings through a dedicated tmux client.
- Display the copy-mode viewport, cursor, and selection, including scrolled and rectangular selections.
- Copy text confirmed from the app to the iOS clipboard; add a selection-copy menu, paste controls, and terminal links.
- Reconnect interrupted WebSocket streams, show slow-response and reconnecting indicators, and discard stale queued direct input after a disconnect.
- Choose synchronized or independent pane navigation and restore the last selected pane.
- Improve Japanese composition, hardware keyboard navigation, text-size controls, and Unicode cursor alignment.
- Show permission-waiting panes and filter non-actionable coding-agent notifications.
- Localize the interface, accessibility descriptions, errors, and camera permission prompt in English and Japanese.

### Daemon

- Include pane geometry, window dimensions, zoom state, and effective pane border settings in the session API.

- Add clipboard messages and copy-mode cursor/selection metadata to pane streams.
- Respect tmux key bindings when detecting copy confirmation from the app.
- Improve stream timeouts, pane/session events, and independent client selection.

### Upgrading

Update both the app and `reattachd` to 2.0.0 for the new tmux and clipboard features. Reattach uses your tmux configuration; it does not replace your key bindings. Automatic clipboard transfer follows copy bindings that create a tmux paste buffer. Custom asynchronous scripts or bindings that suppress that buffer may require the app's selection-copy menu.

This release improves connection recovery; it does not claim to fix the separately observed tmux server crash.
